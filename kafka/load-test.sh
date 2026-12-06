#!/bin/bash
# Prueba de carga de Kafka (materia 3.3.2): inunda un topic con N mensajes usando el
# kafka-producer-perf-test que trae la imagen cp-kafka, y reporta el throughput.
#
# Corre DENTRO de la EC2 de infraestructura (donde viven los contenedores del cluster):
#   ssh -i vockey.pem ec2-user@<IP_INFRA> 'bash -s' < infra/kafka/load-test.sh
#   (o bien copiar el script y ejecutarlo ahi)
#
# Variables de entorno opcionales:
#   TOPIC      topic destino (default: loadtest.events)
#   COUNT      cantidad de mensajes (default: 100000)
#   PARTITIONS particiones del topic de prueba (default: 3)
#
# El tuning del broker (retencion, batch, compresion) ya esta aplicado en compose-cluster.yml;
# esto solo demuestra el throughput y, si apuntas a reservations.events, el lag en Kafka-ui.
set -euo pipefail

TOPIC=${TOPIC:-loadtest.events}
COUNT=${COUNT:-100000}
PARTITIONS=${PARTITIONS:-3}

# Busca el contenedor del broker Kafka (el cluster usa kafka1/kafka2/kafka3).
BROKER=$(docker ps --format '{{.Names}}' | grep -E 'kafka[0-9]' | head -n 1)
[ -n "$BROKER" ] || { echo "No se encontro un contenedor Kafka corriendo"; exit 1; }

echo "Broker: $BROKER | topic: $TOPIC | mensajes: $COUNT | particiones: $PARTITIONS"

# Crea el topic si no existe (idempotente; en el cluster RF=3).
docker exec "$BROKER" kafka-topics --create --if-not-exists \
  --bootstrap-server localhost:9092 \
  --topic "$TOPIC" --partitions "$PARTITIONS" --replication-factor 3 >/dev/null

echo "Inundando $TOPIC con $COUNT mensajes..."
docker exec "$BROKER" kafka-producer-perf-test \
  --topic "$TOPIC" \
  --num-records "$COUNT" \
  --record-size 512 \
  --throughput -1 \
  --producer-props bootstrap.servers=localhost:9092 acks=1

echo ""
echo "Listo. Para ver el efecto:"
echo "  1. Kafka-ui (http://<IP_INFRA>:8089) -> Topics -> $TOPIC (size y mensajes)."
echo "  2. Si usaste reservations.events, mira el lag del grupo en kafka-admin"
echo "     (GET /api/kafka/consumer-groups) mientras los consumidores procesan."
