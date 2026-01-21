#!/bin/sh

export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

chain_exists() {
    [ $# -lt 1 ] && return 1
    local chain_name="$1"
    local table=""
    [ $# -ge 2 ] && table="--table $2"
    iptables $table -n -L "$chain_name" >/dev/null 2>&1
}

add_to_forward() {
    local intf="$1"
    if ! iptables -nvL FORWARD | grep -q -- "$intf"; then
        iptables --wait -A FORWARD -o "$intf" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        iptables --wait -A FORWARD -o "$intf" -j DOCKER
        iptables --wait -A FORWARD -i "$intf" ! -o "$intf" -j ACCEPT
        iptables --wait -A FORWARD -i "$intf" -o "$intf" -j ACCEPT
    fi
}

add_to_nat() {
    local intf="$1"
    local subnet="$2"
    iptables --wait -t nat -A POSTROUTING -s "$subnet" ! -o "$intf" -j MASQUERADE
    iptables --wait -t nat -A DOCKER -i "$intf" -j RETURN
}

add_to_docker_isolation() {
    local intf="$1"
    iptables --wait -A DOCKER-ISOLATION-STAGE-1 -i "$intf" ! -o "$intf" -j DOCKER-ISOLATION-STAGE-2
    iptables --wait -A DOCKER-ISOLATION-STAGE-2 -o "$intf" -j DROP
}

DOCKER_INT="docker0"
DOCKER_NETWORK="172.17.0.0/16"

# Limpeza
iptables-save | grep -v -- '-j DOCKER' | iptables-restore --wait

for ch in DOCKER DOCKER-ISOLATION-STAGE-1 DOCKER-ISOLATION-STAGE-2 DOCKER-USER; do
    chain_exists "$ch"       && iptables --wait -F "$ch"       2>/dev/null
    chain_exists "$ch" "nat" && iptables --wait -t nat -F "$ch" 2>/dev/null
done

for ch in DOCKER DOCKER-ISOLATION-STAGE-1 DOCKER-ISOLATION-STAGE-2 DOCKER-USER; do
    chain_exists "$ch"       && iptables --wait -X "$ch"       2>/dev/null
    chain_exists "$ch" "nat" && iptables --wait -t nat -X "$ch" 2>/dev/null
done

# Criação (ignora erro se já existe)
iptables --wait -N DOCKER                        2>/dev/null || true
iptables --wait -N DOCKER-ISOLATION-STAGE-1      2>/dev/null || true
iptables --wait -N DOCKER-ISOLATION-STAGE-2      2>/dev/null || true
iptables --wait -N DOCKER-USER                   2>/dev/null || true
iptables --wait -t nat -N DOCKER                 2>/dev/null || true

iptables --wait -A FORWARD -j DOCKER-USER
iptables --wait -A FORWARD -j DOCKER-ISOLATION-STAGE-1

add_to_forward "$DOCKER_INT"

iptables --wait -t nat -A PREROUTING -m addrtype --dst-type LOCAL -j DOCKER
iptables --wait -t nat -A OUTPUT ! -d 127.0.0.0/8 -m addrtype --dst-type LOCAL -j DOCKER
iptables --wait -t nat -A POSTROUTING -s "$DOCKER_NETWORK" ! -o "$DOCKER_INT" -j MASQUERADE

# Redes bridge
bridges=$(docker network ls -q --filter driver=bridge 2>/dev/null)

for bridge in $bridges; do
    name=$(docker network inspect -f '{{or (index .Options "com.docker.network.bridge.name") (printf "br-%.12s" .Id)}}' "$bridge" 2>/dev/null)
    subnet=$(docker network inspect -f '{{(index .IPAM.Config 0).Subnet}}' "$bridge" 2>/dev/null)

    [ -z "$name" ] || [ -z "$subnet" ] && continue

    add_to_nat "$name" "$subnet"
    add_to_forward "$name"
    add_to_docker_isolation "$name"
done

# Containers
containers=$(docker ps -q 2>/dev/null)

[ -z "$containers" ] && exit 0

for container in $containers; do
    netmode=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$container" 2>/dev/null)

    if [ "$netmode" = "default" ] || [ "$netmode" = "bridge" ]; then
        DOCKER_NET_INT="$DOCKER_INT"
        ipaddr=$(docker inspect -f '{{.NetworkSettings.IPAddress}}' "$container" 2>/dev/null)
    else
        ipaddr=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$netmode\").IPAddress}}" "$container" 2>/dev/null)
        net_id=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$netmode\").NetworkID}}" "$container" 2>/dev/null | cut -c1-12)
        DOCKER_NET_INT=$(docker network inspect -f '{{or (index .Options "com.docker.network.bridge.name") (printf "br-%.12s" .Id)}}' "$net_id" 2>/dev/null)
        [ -z "$DOCKER_NET_INT" ] && DOCKER_NET_INT="$DOCKER_INT"
    fi

    [ -z "$ipaddr" ] && continue

    docker port "$container" 2>/dev/null | while IFS= read -r line; do
        [ -z "$line" ] && continue

        # Pula IPv6 bindings de forma segura
        if echo "$line" | grep -q -- '->\[::\]'; then
            continue
        fi

        dst=$(echo "$line" | awk -F ' -> ' '{print $1}' | tr -d ' ')
        src=$(echo "$line" | awk -F ' -> ' '{print $2}' | tr -d ' ')

        dst_port=$(echo "$dst" | cut -d/ -f1)
        dst_proto=$(echo "$dst" | cut -d/ -f2 | tr '[:upper:]' '[:lower:]')
        src_ip=$(echo "$src" | cut -d: -f1)
        src_port=$(echo "$src" | cut -d: -f2-)

        # Validações extras
        case "$dst_port" in ''|*[!0-9]*) continue ;; esac
        case "$src_port"  in ''|*[!0-9]*) continue ;; esac
        [ -z "$dst_proto" ] && continue

        iptables --wait -A DOCKER -d "${ipaddr}/32" ! -i "$DOCKER_NET_INT" -o "$DOCKER_NET_INT" \
            -p "$dst_proto" -m "$dst_proto" --dport "$dst_port" -j ACCEPT 2>/dev/null

        iptables --wait -t nat -A POSTROUTING -s "${ipaddr}/32" -d "${ipaddr}/32" \
            -p "$dst_proto" -m "$dst_proto" --dport "$dst_port" -j MASQUERADE 2>/dev/null

        opt_src=""
        [ "$src_ip" != "0.0.0.0" ] && [ -n "$src_ip" ] && opt_src="-d ${src_ip}/32 "

        iptables --wait -t nat -A DOCKER $opt_src ! -i "$DOCKER_NET_INT" \
            -p "$dst_proto" -m "$dst_proto" --dport "$src_port" \
            -j DNAT --to-destination "${ipaddr}:${dst_port}" 2>/dev/null
    done
done

iptables --wait -A DOCKER-ISOLATION-STAGE-1 -j RETURN
iptables --wait -A DOCKER-ISOLATION-STAGE-2 -j RETURN
iptables --wait -A DOCKER-USER -j RETURN

if ! iptables -t nat -nvL DOCKER | grep -q -- "$DOCKER_INT"; then
    iptables --wait -t nat -I DOCKER -i "$DOCKER_INT" -j RETURN
fi

exit 0
