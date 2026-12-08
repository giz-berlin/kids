#!/bin/bash

set -e
set -a

# By default, podman includes the /etc/hosts file of the host system in the /etc/hosts of the
# containers. We have to disable that behavior, because we have already modified the host system file so that the service hostnames
# from the perspectives of the containers and the host can match:
#    host /etc/hosts: 127.0.0.1 host.docker.internal[=$PODMAN_SERVICE_HOSTNAME]
#    container /etc/hosts: <host ip> host.docker.internal   [will be automatically inserted by podman, but ONLY if DNS name
#                                                            not already contained in file previously]
# See https://github.com/containers/common/blob/main/docs/containers.conf.5.md
export CONTAINERS_CONF=$(realpath ./config/containers.conf)

progress_msg() {
  # Color in blue
  printf "\033[0;34m# %s \033[0m\n" "$1"
}

source .env
source .env.private

sign() {
    SERVICE_NAME=$1
    HOST_NAME=$2
    EXTFILE="$SERVICE_NAME.ext"
    cat > "$EXTFILE" <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage = digitalSignature, nonRepudiation, keyEncipherment, dataEncipherment
subjectAltName = @alt_names

[alt_names]
DNS.1 = $HOST_NAME
EOF

    progress_msg "Signing certificate for $SERVICE_NAME and hostname $HOST_NAME using local CA"
    openssl x509 -req -in "$SERVICE_NAME.csr" -CA "$KIDS_CA_NAME.crt" -CAkey "$KIDS_CA_NAME.key" \
        -CAcreateserial -out "$SERVICE_NAME.crt" -days $CERTIFICATE_VALIDITY -sha256 -extfile "$EXTFILE"

    progress_msg "WARN: Making $SERVICE_NAME.key world-readable"
    chmod 644 $SERVICE_NAME.key
}

restart_if_possible() {
  CONTAINER_NAME=$1
  # Inspecting the container works iff it exists
  if podman container inspect $CONTAINER_NAME >/dev/null; then
      progress_msg "(Re)starting $CONTAINER_NAME"
      # Note: Not using restart here, because this sometimes fails to bind the exposed ports (which appear to be still
      # in use by the very container *itself*)...
      podman stop $CONTAINER_NAME
      podman start $CONTAINER_NAME
      return 0
  fi

  return 1
}

progress_msg "Checking if /etc/hosts file is correctly setup"
if grep "^127.0.0.1 $PODMAN_SERVICE_HOSTNAME" /etc/hosts; [ $? -ne 0 ]; then
    echo "a line '127.0.0.1 $PODMAN_SERVICE_HOSTNAME' must be contained in /etc/hosts file!"
    exit 1
else
    echo "OK"
fi

if [ ! -d local_ca ]; then
  progress_msg "Generating local CA with name $KIDS_CA_NAME".
  mkdir local_ca
  cd local_ca
  openssl genrsa -out "$KIDS_CA_NAME.key" 4096
  openssl req -x509 -new -nodes -key "$KIDS_CA_NAME.key" -sha256 -days $CERTIFICATE_VALIDITY -out "$KIDS_CA_NAME.crt" \
     -subj "/C=US/ST=Local/L=Local/O=MyOrg/OU=Dev/CN=KIDS Local CA"
  cd ..
fi

if restart_if_possible $KEYCLOAK_CONTAINER_NAME; [ $? -ne 0 ]; then
  cd local_ca
  progress_msg "Generating certificate for $KEYCLOAK_CONTAINER_NAME"
  openssl genrsa -out "$KEYCLOAK_CONTAINER_NAME.key" 2048
  openssl req -new -key "$KEYCLOAK_CONTAINER_NAME.key" -out "$KEYCLOAK_CONTAINER_NAME.csr" \
      -subj "/C=US/ST=Local/L=Local/O=MyOrg/OU=Dev/CN=$PODMAN_SERVICE_HOSTNAME"
  sign $KEYCLOAK_CONTAINER_NAME $PODMAN_SERVICE_HOSTNAME

  cd ..

  SPI_JAR_COUNT=$(ls ../keycloak/keycloak-webhook-spi-*.jar 2>/dev/null | wc -l)
  if [ "$SPI_JAR_COUNT" -ne 1 ]; then
    echo "Found $SPI_JAR_COUNT keycloak-webhook-spi-<version>.jar files in ../keycloak, but exactly one is required."
    echo "Download the keycloak-webhook-spi jar from the latest pipeline in https://rechenknecht.net/giz/keycloak/keycloak-webhook-spi and place it in ../keycloak!"
    exit 1
  fi
  cp ../keycloak/keycloak-webhook-spi-*.jar ../keycloak/keycloak-webhook-spi.jar

  progress_msg "Starting $KEYCLOAK_CONTAINER_NAME podman container with hostname $PODMAN_SERVICE_HOSTNAME"
  envsubst < config/keycloak_realm_giz.tpl.json > config/keycloak_realm_giz.json
  podman run \
      -d --name $KEYCLOAK_CONTAINER_NAME \
      -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD=password \
      -e KC_HEALTH_ENABLED=true -e KC_HOSTNAME_STRICT=false \
      -e KC_HTTPS_CERTIFICATE_FILE=/opt/keycloak/ca/$KEYCLOAK_CONTAINER_NAME.crt \
      -e KC_HTTPS_CERTIFICATE_KEY_FILE=/opt/keycloak/ca/$KEYCLOAK_CONTAINER_NAME.key \
      -v "./local_ca:/opt/keycloak/ca" -v "./config/keycloak_realm_giz.json:/opt/keycloak/data/import/keycloak_realm_giz.json" \
      -v "../keycloak/keycloak-webhook-spi.jar:/opt/keycloak/providers/keycloak-webhook-spi.jar" \
      -v "../keycloak/webhook-config.json:/opt/keycloak/conf/webhook-config.json" \
      -p "0.0.0.0:8443:8443" -p "127.0.0.1:9000:9000" \
      quay.io/keycloak/keycloak:26.2 start --import-realm
fi

progress_msg "Awaiting $KEYCLOAK_CONTAINER_NAME to be healthy..."
until curl --insecure --head -fsS https://$PODMAN_SERVICE_HOSTNAME:9000/health/ready --http1.1
do
    echo "--> Not yet healthy"
    sleep 5;
done
progress_msg "OK - $KEYCLOAK_CONTAINER_NAME has started"

progress_msg "Creating kentix_e2e_config.toml from environment variables"
envsubst < config/kentix_e2e_config.tpl.toml > config/kentix_e2e_config.toml
