#!/usr/bin/env bash
# ==============================================================================
# backup-db.sh — Dump de PostgreSQL, cifrado con age → almacenamiento S3-compatible
# ==============================================================================
# EJEMPLO FUNCIONAL, no un mandato de stack. Implementa el default de backups que
# declares en docs/architecture/stack.md: dump comprimido diario a un bucket con
# retención configurable. Habla S3, así que sirve tal cual con cualquier
# almacenamiento compatible; si tu base de datos no es PostgreSQL, este archivo es
# el punto de partida — cambia `pg_dump`/`pg_restore` por su equivalente y el resto
# se queda igual. Si el producto no tiene base de datos, bórralo.
#
# EL DUMP SE CIFRA ANTES DE SALIR DEL SERVIDOR. La base tiene datos personales, y sin
# cifrar los lee cualquiera con acceso al bucket: una credencial filtrada valía lo
# mismo que la base entera. Se cifra con la llave PÚBLICA de age: el servidor puede
# cifrar pero no descifrar, y la privada vive solo en tu gestor de credenciales.
#
# Requisitos en el host: pg_dump (postgresql-client), age y AWS CLI v2.
# Llaves, una vez: `age-keygen -o backup.key` → la línea «public key: age1…» va a
# AGE_RECIPIENT; el archivo entero, a tu gestor de credenciales, y se borra del disco.
#
# Variables de entorno (los valores reales viven en tu gestor de credenciales y
# llegan vía .env; ver docs/conventions/secrets.md):
#   DATABASE_URL             postgres://usuario:clave@host:5432/basedatos (obligatoria)
#   BACKUP_S3_ENDPOINT       endpoint del servicio S3-compatible          (obligatoria)
#   BACKUP_S3_ACCESS_KEY_ID  credencial del token de acceso               (obligatoria)
#   BACKUP_S3_SECRET_KEY     credencial del token de acceso               (obligatoria)
#   BACKUP_S3_BUCKET         bucket destino, p. ej. miapp-backups         (obligatoria;
#                            distinto del bucket de archivos de la app)
#   BACKUP_PREFIX            prefijo dentro del bucket (default: db)
#   AGE_RECIPIENT            llave PÚBLICA de age (age1…)                 (obligatoria)
#   BACKUP_RETENTION_DAYS    días que se conservan los dumps (default: 30)
#
# Uso:
#   ./scripts/backup-db.sh                       # manual
#   cron (VPS): 0 3 * * * cd /ruta/app && ./scripts/backup-db.sh >> /var/log/backup-db.log 2>&1
#   Con orquestador: ejecútalo con cron en el host, o como comando programado del contenedor.
#
# Restore — PRUÉBALO CADA MES. Un respaldo que nunca se restauró es una suposición:
#   export AWS_ACCESS_KEY_ID=$BACKUP_S3_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY=$BACKUP_S3_SECRET_KEY
#   aws s3 cp "s3://$BACKUP_S3_BUCKET/db/<archivo>.dump.age" . \
#     --endpoint-url "$BACKUP_S3_ENDPOINT"
#   age --decrypt --identity backup.key <archivo>.dump.age > <archivo>.dump
#   pg_restore --clean --no-owner --dbname "$DATABASE_URL" <archivo>.dump
# ==============================================================================
set -euo pipefail

: "${DATABASE_URL:?Falta DATABASE_URL}"
: "${BACKUP_S3_ENDPOINT:?Falta BACKUP_S3_ENDPOINT}"
: "${BACKUP_S3_ACCESS_KEY_ID:?Falta BACKUP_S3_ACCESS_KEY_ID}"
: "${BACKUP_S3_SECRET_KEY:?Falta BACKUP_S3_SECRET_KEY}"
: "${BACKUP_S3_BUCKET:?Falta BACKUP_S3_BUCKET}"
: "${AGE_RECIPIENT:?Falta AGE_RECIPIENT (llave pública de age; ver cabecera)}"

BACKUP_PREFIX="${BACKUP_PREFIX:-db}"
BACKUP_RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-30}"
export AWS_ACCESS_KEY_ID="$BACKUP_S3_ACCESS_KEY_ID"
export AWS_SECRET_ACCESS_KEY="$BACKUP_S3_SECRET_KEY"

# Nombre del archivo: <basedatos>_<timestamp UTC>.dump.age
db_name="$(basename "${DATABASE_URL%%\?*}")"
timestamp="$(date -u +%Y-%m-%dT%H-%M-%SZ)"
dump_file="${db_name}_${timestamp}.dump.age"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

echo "→ pg_dump de ${db_name}, cifrado con age…"
# Por tubería: el dump en claro no toca el disco. Con pipefail, si pg_dump falla
# falla todo, aunque age haya escrito un archivo.
pg_dump --format=custom --no-owner "$DATABASE_URL" \
  | age --recipient "$AGE_RECIPIENT" --output "${tmp_dir}/${dump_file}"

# Un dump vacío no es una copia. Medido con PostgreSQL 18: sin nada que cifrar, age
# deja ~200 bytes (su cabecera); una base recién creada y sin tablas ya da ~1.080.
# El umbral va en medio y lejos de los dos.
size="$(wc -c <"${tmp_dir}/${dump_file}" | tr -d ' ')"
[ "$size" -gt 512 ] || { echo "✗ el dump cifrado pesa ${size} bytes: pg_dump no escribió nada"; exit 1; }

echo "→ subiendo a s3://${BACKUP_S3_BUCKET}/${BACKUP_PREFIX}/${dump_file}…"
aws s3 cp "${tmp_dir}/${dump_file}" \
  "s3://${BACKUP_S3_BUCKET}/${BACKUP_PREFIX}/${dump_file}" \
  --endpoint-url "$BACKUP_S3_ENDPOINT" --only-show-errors

echo "→ aplicando retención de ${BACKUP_RETENTION_DAYS} días…"
# date -d es GNU (Linux); date -v es BSD (macOS) — se intenta la primera y se cae a la segunda
cutoff_date="$(date -u -d "-${BACKUP_RETENTION_DAYS} days" +%Y-%m-%d 2>/dev/null \
  || date -u -v "-${BACKUP_RETENTION_DAYS}d" +%Y-%m-%d)"
aws s3 ls "s3://${BACKUP_S3_BUCKET}/${BACKUP_PREFIX}/" --endpoint-url "$BACKUP_S3_ENDPOINT" \
  | while read -r obj_date _obj_time _obj_size obj_name; do
      [ -n "$obj_name" ] || continue
      if [[ "$obj_date" < "$cutoff_date" ]]; then
        echo "   borrando ${obj_name} (${obj_date})"
        # </dev/null: el bucle lee la lista de copias por la entrada estándar, y un
        # `aws` que también la lea —el contenedor oficial con `docker run -i`— se la
        # come entera: borraba UNA copia por noche, sin error, y el bucket crecía.
        aws s3 rm "s3://${BACKUP_S3_BUCKET}/${BACKUP_PREFIX}/${obj_name}" \
          --endpoint-url "$BACKUP_S3_ENDPOINT" --only-show-errors </dev/null
      fi
    done

echo "✓ backup ${dump_file} completado"
