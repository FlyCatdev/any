#!/usr/bin/env bash
# AnyTLS Easy / Bash. Default: local IP certificate, no inbound HTTP(S) challenge.
# Stage the entire body first: /dev/fd/N (process substitution) is not seekable.
set +x +v
set -eu
umask 077
at_bootstrap() (
    at_stage=$(mktemp /tmp/anytls-install.XXXXXXXXXX)
    trap 'rm -f -- "$at_stage"' EXIT
    cat >"$at_stage"
    [[ $(tail -n 1 "$at_stage") == '# END-ANYTLS-EASY-1' ]] || {
        echo '下载不完整，未安装。' >&2; exit 1;
    }
    bash -n "$at_stage"
    bash "$at_stage" "$@" <&3 3<&-
)
at_bootstrap "$@" 3<&0 <<'END_ANYTLS_INSTALLER_BASH'
#!/usr/bin/env bash
set +x +v
set -Eeuo pipefail
umask 077
ulimit -c 0
export LC_ALL=C
unset PASS SSLKEYLOGFILE
readonly NAME=anytls-easy SVC=anytls-easy.service USERNAME_AT=anytlseasy
readonly ROOT=/opt/anytls-easy SEED=/etc/credstore/anytls-easy.seed
readonly APP=$ROOT/anytls.sh BIN=$ROOT/sing-box META=$ROOT/node.conf LINK=/usr/local/bin/anytls
readonly SD=/etc/systemd/system/anytls-easy.service RC=/etc/init.d/anytls-easy
readonly VERSION=1.14.9
HOST= SNI= PORT=random AUTO_PORT=0 LISTEN= CERT= KEY= CA= EMAIL= ARCHIVE= ACME=0 INIT= UNIT=
CHALLENGE=auto SELF=0 COMPAT=0
TMP= PHASE= made_unit=0 made_seed=0 made_user=0 made_link=0
err() { printf '错误：%s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }
exists() { [[ -e $1 || -L $1 ]]; }
require() {
    local a
    for a; do command -v "$a" >/dev/null || err "缺少 $a；运行安装脚本的 deps 子命令安装依赖。"; done
}
help_text() {
    cat <<'HELP'
AnyTLS Easy · Bash
  bash install.sh                                     自动安装：本地生成 IP 证书，不占用 80/443
  bash install.sh auto [IP] [--port 8443]             指定地址或端口；省略则自动选择
  bash install.sh auto --strict                       本地 IP 证书，客户端须单独信任公有证书
  bash install.sh auto --acme [--challenge 80|443]    可选：公信证书，需要公网验证端口
  bash install.sh menu                                手动配置或管理菜单
  bash install.sh install vpn.example.org --acme       域名模式
  bash install.sh install HOST --cert FILE --key FILE   使用现有证书
  bash install.sh --ssh user@server [--identity FILE] [--ssh-port 22] auto
  bash install.sh deps                                 显式安装系统依赖
  anytls [status | restart | rotate --yes | uninstall --yes]
端口：默认从 TCP 10000–29999 随机选择空闲端口；可用 --port 9443 指定，或 --port random 随机。
安装选项：--sni 域名 --listen 监听IP --email 邮箱 --ca-file 路径 --archive 发行包
默认 IP 直连链接跳过服务器证书验证，有中间人风险；使用 --strict 可保留客户端校验。
安装后自动设置开机启动。新链接只向交互终端显示一次；不接管已存在的服务。
HELP
}

remote() {
    local target=${2:-} port=22 id= tmp dest arg q cmd='' rc=0
    [[ -t 0 && -t 1 ]] || err '请在交互终端执行远程部署。'
    [[ $target =~ ^([a-zA-Z0-9_][a-zA-Z0-9_.-]*@)?[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || err 'SSH 参数应为 user@host 或主机别名。'
    shift 2
    while (($#)); do
        case "$1" in
            --ssh-port) port=${2:?}; shift 2;;
            --identity) id=${2:?}; shift 2;;
            *) break;;
        esac
    done
    [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 )) || err 'SSH 端口无效。'
    require ssh scp
    local -a opts=(-o StrictHostKeyChecking=yes -o ForwardAgent=no -o ClearAllForwardings=yes)
    if [[ -n $id ]]; then opts+=(-o IdentitiesOnly=yes -i "$id"); fi
    tmp=$(ssh -T -p "$port" "${opts[@]}" "$target" 'umask 077; mktemp -d /tmp/anytls.XXXXXXXXXX')
    [[ $tmp =~ ^/tmp/anytls\.[a-zA-Z0-9]{10}$ ]] || err '远端临时路径异常。'
    dest=$tmp/anytls.sh
    for arg; do
        [[ $arg =~ ^[a-zA-Z0-9_./:@+-]+$ ]] || err '远程参数仅支持普通域名、IP、邮箱和不带空格的路径。'
        printf -v q " '%s'" "$arg"; cmd+=$q
    done
    if scp -q -P "$port" "${opts[@]}" "${BASH_SOURCE[0]}" "$target:$dest"; then
        ssh -t -p "$port" "${opts[@]}" "$target" \
            "if [ \"\$(id -u)\" = 0 ]; then exec bash '$dest'$cmd; else exec sudo bash '$dest'$cmd; fi" || rc=$?
    else rc=1; fi
    ssh -T -p "$port" "${opts[@]}" "$target" "rm -f -- '$dest' && rmdir -- '$tmp'" || say "请检查远端临时目录 $tmp"
    return "$rc"
}

dependencies() {
    if command -v apt-get >/dev/null; then
        export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
        apt-get update && apt-get install -y --no-install-recommends bash openssl ca-certificates curl tar gzip coreutils util-linux iproute2 gawk diffutils
    elif command -v apk >/dev/null; then
        apk add --no-cache bash openssl ca-certificates curl tar gzip coreutils util-linux iproute2 gawk su-exec diffutils
    elif command -v dnf >/dev/null; then
        dnf install -y bash openssl ca-certificates curl tar gzip coreutils util-linux iproute gawk diffutils
    else err '请安装 Bash、OpenSSL、CA、curl 或 wget、tar、gzip、coreutils、flock 和 ss。'; fi
}
ensure_auto_deps() {
    local cmd missing=0
    local -a needed=(openssl sha256sum awk od timeout flock stat mktemp readlink cmp ss ip install tar gzip)
    if [[ -f /etc/alpine-release ]]; then needed+=(su-exec); fi
    for cmd in "${needed[@]}"; do
        command -v "$cmd" >/dev/null || missing=1
    done
    command -v curl >/dev/null || command -v wget >/dev/null || missing=1
    [[ -s /etc/ssl/certs/ca-certificates.crt || -s /etc/pki/tls/certs/ca-bundle.crt || -s /etc/ssl/cert.pem ]] || missing=1
    if ((missing)); then
        say '缺少运行依赖，正在通过系统包管理器安装。'
        dependencies || err '依赖安装失败。请检查系统软件源。'
    fi
    require "${needed[@]}"
}

arch_info() {
    case "$(uname -m)" in
        x86_64|amd64) ARCH=amd64; SHA=24cadd90f6907ea0c5786a7dd61a3bfc1aa6b6fd0c4455fcf8737b57f6018f33;;
        arm64|aarch64) ARCH=arm64; SHA=4b5430e10694163a03abe0781213a4e1d9120394c21b65edcd6337d1b3a0d505;;
        armv7l) ARCH=armv7; SHA=10c9e594182f92185281fd7c860d50541ccbff7c2b95bfb141e7c006ab8a3cba;;
        armv6l) ARCH=armv6; SHA=3328a6a92a3b9a35f94a39977b688561070958a7666cfb44c9b7be55767f486d;;
        i?86) ARCH=386; SHA=b398d04fd8a63041278f01994c86394a2daf5f66cdabfded2887ea25a01e74ad;;
        riscv64) ARCH=riscv64; SHA=57866ecbc89e555e373bed8cdac946c98f5b0cd5662a94a46fa62899535c31a1;;
        *) err "不支持的架构：$(uname -m)";;
    esac
}
fetch_core() {
    local stem url a
    arch_info
    stem=sing-box-$VERSION-linux-$ARCH
    url=https://github.com/SagerNet/sing-box/releases/download/v$VERSION/$stem.tar.gz
    a=$TMP/core.tar.gz
    say "内核 sing-box $VERSION / $ARCH，校验 SHA-256"
    if [[ -n $ARCHIVE ]]; then
        [[ -f $ARCHIVE ]] || err '离线包不是普通文件。'
        cp -- "$ARCHIVE" "$a"
    elif ! command -v curl >/dev/null || ! curl -q -fLsS --proto '=https' --proto-redir '=https' --retry 1 --connect-timeout 12 --max-time 180 -o "$a" "$url"; then
        require wget
        wget -q -T 60 -t 3 -O "$a" "$url"
    fi
    [[ $(sha256sum <"$a") == "$SHA  -" ]] || err '发行包 SHA-256 校验失败，未运行该文件。'
    tar -xOzf "$a" "$stem/sing-box" >"$TMP/core"
    chmod 700 "$TMP/core"
    [[ $("$TMP/core" version) == "sing-box version $VERSION"* ]] || err '内核版本不匹配。'
}

init_detect() {
    local v
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null; then
        v=$(systemctl --version | awk 'NR==1 {print $2}')
        [[ $v =~ ^[0-9]+$ ]] && ((v >= 247)) || err '需要 systemd 247 或更新版本。'
        INIT=systemd; UNIT=$SD
    elif [[ -f /etc/alpine-release && -d /run/openrc ]]; then
        require rc-service rc-update supervise-daemon su-exec adduser deluser
        INIT=openrc; UNIT=$RC
    else err '需要 Linux systemd 247+ 或 Alpine OpenRC，不能在无 init 的普通容器内安装。'; fi
}

svc() {
    if [[ $INIT == systemd ]]; then systemctl "$1" "$SVC"; else
        case $1 in
            enable) rc-update add "$NAME" default;;
            disable) rc-update del "$NAME" default;;
            is-active) rc-service "$NAME" status;;
            is-enabled) [[ -e /etc/runlevels/default/$NAME ]];;
            *) rc-service "$NAME" "$1";;
        esac
    fi
}
reload_manager() { if [[ $INIT == systemd ]]; then systemctl daemon-reload; fi; }
active() { svc is-active >/dev/null 2>&1; }
enabled() { svc is-enabled >/dev/null 2>&1; }

valid_name() {
    local s=$1 z
    local -a parts
    [[ -n $s && ${#s} -le 253 ]] || return 1
    if [[ $s == *:* ]]; then
        [[ $s =~ ^[a-fA-F0-9:]+$ && $s != *:::* && ${#s} -le 39 ]] || return 1
        [[ $s != *::*::* ]] || return 1
        IFS=: read -r -a parts <<< "$s"
        if [[ $s == *::* ]]; then
            ((${#parts[@]}<=8)) || return 1
        else ((${#parts[@]}==8)) && [[ $s != :* && $s != *: ]] || return 1; fi
        for z in "${parts[@]}"; do ((${#z}<=4)) || return 1; done
    else
        [[ $s =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ && $s != *..* && $s != *. ]] || return 1
        IFS=. read -r -a parts <<< "$s"
        for z in "${parts[@]}"; do [[ $z != -* && $z != *- && ${#z} -le 63 ]] || return 1; done
        if [[ $s =~ ^[0-9.]+$ ]]; then
            ((${#parts[@]}==4)) || return 1
            for z in "${parts[@]}"; do [[ $z =~ ^(0|[1-9][0-9]{0,2})$ ]] && ((10#$z<=255)) || return 1; done
        fi
    fi
    return 0
}
is_ip() {
    [[ $1 == *:* || $1 =~ ^[0-9.]+$ ]] && valid_name "$1"
}
public_ip() {
    local ip=${1,,} a b c d
    is_ip "$ip" || return 1
    if [[ $ip == *:* ]]; then
        [[ $ip =~ ^[23][a-f0-9]{3}: && ! $ip =~ ^(2001:0?db8:|2001:0:|2002:|3fff:) ]]
        return
    fi
    IFS=. read -r a b c d <<< "$ip"
    (( a>0 && a<224 && a!=10 && a!=127 &&
       !(a==100 && b>=64 && b<=127) && !(a==169 && b==254) &&
       !(a==172 && b>=16 && b<=31) && !(a==192 && b==168) &&
       !(a==192 && b==0 && (c==0 || c==2)) && !(a==192 && b==88 && c==99) &&
       !(a==198 && (b==18 || b==19 || (b==51 && c==100))) &&
       !(a==203 && b==0 && c==113) ))
}
ip_echo() {
    local url=$1
    if command -v curl >/dev/null; then
        curl -q -4fsS --noproxy '*' --proto '=https' --connect-timeout 3 --max-time 6 --max-filesize 128 "$url" 2>/dev/null
    else
        timeout 7 wget -4 -Y off -q -T 5 -t 1 -O- "$url" 2>/dev/null | head -c 128
    fi
}
detect_ip() {
    local v p endpoint answer first='' second='' ssh_host='' primary='' _item
    local -a ips=()
    if [[ -n ${SSH_CONNECTION:-} ]]; then
        read -r _item _item ssh_host _item <<< "$SSH_CONNECTION"
    fi
    for v in 4 6; do
        ips=()
        while IFS= read -r p; do
            if public_ip "$p"; then
                if [[ $p == "$ssh_host" ]]; then printf '%s\n' "$p"; return 0; fi
                ips+=("$p")
            fi
        done < <(ip -o "-$v" addr show scope global | awk '!/ tentative | deprecated | temporary / {sub(/\/.*/,"",$4);print $4}')
        if ((${#ips[@]}==1)); then printf '%s\n' "${ips[0]}"; return 0; fi
        if ((${#ips[@]}>1)); then
            primary=$(ip "-$v" route get "$([[ $v == 4 ]] && echo 1.1.1.1 || echo 2606:4700:4700::1111)" 2>/dev/null |
                awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1);exit}}') || primary=''
            for p in "${ips[@]}"; do
                if [[ $p == "$primary" ]]; then printf '%s\n' "$p"; return 0; fi
            done
        fi
        if [[ $v == 4 ]]; then
            # One-to-one NAT: require two independent HTTPS replies to agree.
            for endpoint in https://checkip.amazonaws.com https://api.ipify.org https://ipv4.icanhazip.com; do
                answer=$(ip_echo "$endpoint") || continue
                answer=${answer%$'\r'}
                [[ $answer != *:* ]] && public_ip "$answer" || continue
                if [[ $answer == "$first" ]]; then printf '%s\n' "$answer"; return 0; fi
                if [[ -n $first ]]; then
                    if [[ $second == "$answer" ]]; then printf '%s\n' "$answer"; return 0; fi
                    second=$answer
                else first=$answer; fi
            done
        fi
    done
    err '无法可靠识别公网 IP；可用 bash install.sh auto 公网IP 显式指定。'
}
choose_challenge() {
    local busy h=0 t=0
    busy=$(ss -Hlnt 'sport = :80') || err '无法检查 TCP 80。'
    if [[ -z $busy && $PORT != 80 ]]; then h=1; fi
    busy=$(ss -Hlnt 'sport = :443') || err '无法检查 TCP 443。'
    if [[ -z $busy && $PORT != 443 ]]; then t=1; fi
    case $CHALLENGE in
        auto)
            if ((h && t)); then CHALLENGE=both
            elif ((h)); then CHALLENGE=80
            elif ((t)); then CHALLENGE=443
            else err 'TCP 80 和 443 都不可用。不会停止现有服务；可用 auto --self-signed 或自备证书。'; fi;;
        80) ((h)) || err 'TCP 80 正在使用。';;
        443) ((t)) || err 'TCP 443 正在使用。';;
        *) err '--challenge 仅支持 80 或 443。';;
    esac
    if [[ $CHALLENGE == both ]]; then
        say 'ACME 自动选择 HTTP-01 或 TLS-ALPN-01，请确保 TCP 80 或 443 公网可达。'
    else say "申请及续期验证使用 TCP $CHALLENGE，请保持公网可达。"; fi
}
auto_args() {
    local addr='' mode='' requested=''
    if (($#)) && [[ $1 != --* ]]; then addr=$1; shift; fi
    local -a opts=()
    while (($#)); do
        case $1 in
            --strict|--self-signed) requested=--self-signed; shift;;
            --acme) requested=--acme; shift;;
            --challenge|--email) requested=--acme; opts+=("$1" "${2:?}"); shift 2;;
            --port|--archive|--listen) opts+=("$1" "${2:?}"); shift 2; continue;;
            *) err 'auto 支持 [IP]、--port、--strict、--acme、--challenge、--archive、--listen 和 --email。';;
        esac
        [[ -z $mode || $mode == "$requested" ]] || err '不能混用本地自签和 ACME。'
        mode=$requested
    done
    if [[ -z $addr ]]; then addr=$(detect_ip); fi
    is_ip "$addr" || err 'auto 只接受 IP 地址，域名请使用 install。'
    if [[ $mode == --acme ]]; then public_ip "$addr" || err '公共 IP 证书需要可路由的公网地址。'; fi
    say "AnyTLS 直连 IP：$addr"
    ARGS=("$addr")
    if [[ -n $mode ]]; then ARGS+=("$mode"); fi
    ARGS+=("${opts[@]}")
}
file_arg() {
    local p
    [[ $1 =~ ^/[a-zA-Z0-9_./@+-]+$ && -f $1 && -r $1 ]] || err '请使用可读的 PEM 绝对路径，不要包含空格。'
    p=$(readlink -f -- "$1")
    case $p in /dev/*|/proc/*|/sys/*) err '证书和私钥不能放在特殊文件系统中。';; esac
}
free_tcp() {
    local listeners
    listeners=$(ss -Hlnt "sport = :$1") || err '无法检查 TCP 端口。'
    [[ -z $listeners ]] || err "TCP $1 已占用；不会停止其他服务。"
}
tcp_unused() {
    local sockets
    sockets=$(ss -Htan "sport = :$1") || err '无法检查 TCP 端口。'
    [[ -z $sockets ]]
}
choose_tcp() {
    local hex n candidate attempt
    for ((attempt=0; attempt<64; attempt++)); do
        hex=$(openssl rand -hex 2) || err '无法生成随机端口。'
        [[ $hex =~ ^[0-9a-fA-F]{4}$ ]] || err '随机数格式异常。'
        n=$((16#$hex))
        # Rejection sampling: each of the 20000 candidate ports has equal weight.
        ((n < 60000)) || continue
        candidate=$((10000 + n % 20000))
        if tcp_unused "$candidate"; then
            PORT=$candidate
            return 0
        fi
    done
    err '未能随机选出空闲 TCP 端口，请用 --port 指定。'
}
validate_names() {
    valid_name "$HOST" && valid_name "$SNI" || err '地址应为域名或 IP，不要带 https://、端口或路径。'
    valid_name "$LISTEN" && [[ $LISTEN =~ ^[0-9.]+$ || $LISTEN == *:* ]] || err '监听 IP 无效。'
    [[ $PORT =~ ^[1-9][0-9]{0,4}$ ]] && ((PORT <= 65535)) || err '端口需为 1 至 65535。'
    [[ $ACME == 0 || $ACME == 1 ]] || err '配置的证书类型异常。'
    [[ -z $EMAIL || $EMAIL =~ ^[a-zA-Z0-9._+-]+@[a-zA-Z0-9.-]+$ ]] || err '邮箱格式无效。'
}
parse_install() {
    HOST=${1:-}; [[ -n $HOST ]] || err '请输入域名或 IP。'; shift
    while (($#)); do
        case "$1" in
            --acme) ACME=1; shift; continue;;
            --strict|--self-signed) SELF=1; shift; continue;;
            --challenge) CHALLENGE=${2:?};;
            --port) PORT=${2:?};; --listen) LISTEN=${2:?};; --sni) SNI=${2:?};;
            --cert) CERT=${2:?};; --key) KEY=${2:?};; --ca-file) CA=${2:?};;
            --email) EMAIL=${2:?};; --archive) ARCHIVE=${2:?};;
            *) err "未知安装参数：$1";;
        esac
        shift 2
    done
    SNI=${SNI:-$HOST}
    # Only new bare-IP installs use the direct-import policy. Never downgrade
    # a supplied certificate, an ACME request or a legacy strict node.
    if ((!ACME && !SELF)) && [[ -z $CERT$KEY$CA$EMAIL && $CHALLENGE == auto && $HOST == "$SNI" ]] && is_ip "$HOST"; then
        SELF=1
        COMPAT=1
    fi
    if [[ -z $LISTEN ]]; then LISTEN=0.0.0.0; if [[ $HOST == *:* ]]; then LISTEN=::; fi; fi
    if [[ $PORT == random ]]; then AUTO_PORT=1; choose_tcp; fi
    validate_names
    if [[ $INIT == openrc ]] && ((PORT < 1024)); then err 'OpenRC 请选择 1024 以上端口。'; fi
    free_tcp "$PORT"
    if ((ACME)); then
        [[ $INIT == systemd && -z $CERT$KEY$CA && $SELF == 0 ]] ||
            err '内置 ACME 需要 systemd，且不可同时指定已有或自签证书。OpenRC 可用 auto --self-signed。'
        if is_ip "$SNI"; then
            public_ip "$SNI" || err '公共 IP 证书需要公网地址。'
            say '使用内置 ACME 申请并续期短期 IP 证书（无需域名）。'
        else
            [[ $SNI == *.* ]] || err 'ACME 需要公网域名或 IP。'
            if [[ $CHALLENGE == auto ]]; then CHALLENGE=80; fi
        fi
        choose_challenge
    elif ((SELF)); then
        [[ -z $CERT$KEY$CA$EMAIL && $CHALLENGE == auto && $SNI == "$HOST" ]] && is_ip "$HOST" ||
            err '自签模式须使用 IP，不能混用 ACME 配置或其他证书。'
        CERT=$ROOT/ip.crt; KEY=$ROOT/ip.key; CA=$CERT
        say '在本机生成 IP 证书，不申请 ACME，不检查或占用入站 80/443。'
        if ((COMPAT)); then say '注意：默认导入链接启用 TLS，但客户端不验证服务器身份。'; fi
    else
        [[ -z $EMAIL && $CHALLENGE == auto ]] || err '--email、--challenge 仅用于 ACME。'
        if [[ -z $CERT$KEY ]]; then
            CERT=/etc/letsencrypt/live/$SNI/fullchain.pem
            KEY=/etc/letsencrypt/live/$SNI/privkey.pem
        fi
        [[ -f $CERT && -f $KEY ]] || err '请加 --acme，或通过 --cert 和 --key 指定现有证书。'
        file_arg "$CERT"; file_arg "$KEY"
        if [[ -n $CA ]]; then file_arg "$CA"; fi
        openssl x509 -in "$CERT" -noout -checkend 0 >/dev/null || err '证书无效或过期。'
        openssl pkey -in "$KEY" -noout -passin pass: >/dev/null 2>&1 || err '私钥不可读或需要口令。'
    fi
}

make_ip_certificate() {
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -days 365 -subj '/CN=AnyTLS-IP' -addext "subjectAltName=IP:$HOST" \
        -addext 'basicConstraints=critical,CA:FALSE' -addext 'extendedKeyUsage=serverAuth' \
        -keyout "$KEY" -out "$CERT" >/dev/null 2>&1 || err '生成本机 IP 证书失败。'
    chmod 600 "$KEY"
    chmod 644 "$CERT"
}
write_meta() {
    printf '%s\n' 'anytls-bash-v3' "$INIT" "$HOST" "$PORT" "$LISTEN" "$SNI" "$ACME" "$CERT" "$KEY" "$CA" "$EMAIL" "$CHALLENGE" "$SELF" "$COMPAT" >"$META"
    chmod 644 "$META"
}
read_meta() {
    local -a m
    [[ ! -L $ROOT && -f $META && ! -L $META && -f $APP ]] || err '未发现 Bash 版 AnyTLS。'
    mapfile -t m <"$META"
    COMPAT=0
    if [[ ${#m[@]} == 11 && ${m[0]} == anytls-bash-v1 ]]; then
        CHALLENGE=80; SELF=0
    elif [[ ( ${#m[@]} == 13 && ${m[0]} == anytls-bash-v2 ) || ( ${#m[@]} == 14 && ${m[0]} == anytls-bash-v3 ) ]]; then
        CHALLENGE=${m[11]}; SELF=${m[12]}
        [[ $SELF =~ ^[01]$ && $CHALLENGE =~ ^(auto|80|443|both)$ ]] || err '证书模式无效。'
        if [[ ${m[0]} == anytls-bash-v3 ]]; then COMPAT=${m[13]}; fi
        [[ $COMPAT =~ ^[01]$ ]] || err '链接校验选项无效。'
    else err '现有节点不属于本工具。'; fi
    if [[ -n $INIT && $INIT != "${m[1]}" ]]; then err '系统初始化方式已更改。'; fi
    INIT=${m[1]}; HOST=${m[2]}; PORT=${m[3]}; LISTEN=${m[4]}; SNI=${m[5]}
    ACME=${m[6]}; CERT=${m[7]}; KEY=${m[8]}; CA=${m[9]}; EMAIL=${m[10]}
    validate_names
    if ((COMPAT)); then
        [[ $ACME == 0 && $SELF == 1 && $HOST == "$SNI" && $CERT == "$ROOT/ip.crt" && $KEY == "$ROOT/ip.key" ]] &&
            is_ip "$HOST" || err '仅允许本地自签 IP 节点使用兼容链接。'
    fi
}

# Only system credentials hold random seed material. No secret is an argument to a program.
new_seed() {
    ( set -C; openssl rand 32 >"$1" )
    chmod 400 "$1"
}
use_seed() {
    [[ -f $1 && ! -L $1 && $(wc -c <"$1") -eq 32 ]] || err '系统凭据无效。'
    PASS=$(sha256sum <"$1"); PASS=${PASS%% *}
    [[ $PASS =~ ^[0-9a-f]{64}$ ]] || err '生成登录信息失败。'
}
pem_json() {
    awk 'BEGIN{printf "\""} {sub(/\r$/,""); if($0 !~ /^[a-zA-Z0-9+\/= ._-]*$/) exit 1; printf "%s\\n",$0} END{printf "\""}' "$1"
}
config() {
    local mode=$1
    printf '{"log":{"level":"error"},"dns":{"servers":[{"type":"local","tag":"local"}]},'
    printf '"inbounds":[{"type":"anytls","listen":"%s","listen_port":%s,"users":[{"name":"primary","password":"%s"}],"tls":{"enabled":true,"min_version":"1.2"' "$LISTEN" "$PORT" "$PASS"
    if ((ACME)); then
        printf ',"certificate_provider":"auto"}}],"certificate_providers":[{"type":"acme","tag":"auto","provider":"letsencrypt","data_directory":"/var/lib/anytls-easy/acme","domain":["%s"]' "$SNI"
        if is_ip "$SNI"; then
            printf ',"profile":"shortlived","default_server_name":"%s"' "$SNI"
        fi
        case "$CHALLENGE" in
            443) printf ',"disable_http_challenge":true';;
            both) :;;
            *) printf ',"disable_tls_alpn_challenge":true';;
        esac
        if [[ -n $EMAIL ]]; then printf ',"email":"%s"' "$EMAIL"; fi
        printf '}],'
    elif [[ $INIT == openrc ]]; then
        printf ',"certificate":'; pem_json "$CERT"
        printf ',"key":'; pem_json "$KEY"; printf '}}],'
    else
        local crt=$CERT pk=$KEY
        if [[ $mode == serve ]]; then crt=$CREDENTIALS_DIRECTORY/cert; pk=$CREDENTIALS_DIRECTORY/key; fi
        printf ',"certificate_path":"%s","key_path":"%s"}}],' "$crt" "$pk"
    fi
    printf '%s\n' '"outbounds":[{"type":"direct","tag":"wan"}],"route":{"default_domain_resolver":"local","final":"wan","rules":[{"action":"resolve","strategy":"prefer_ipv4"},{"ip_is_private":true,"action":"reject"},{"ip_cidr":["0.0.0.0/8","100.64.0.0/10","169.254.0.0/16","224.0.0.0/4","::1/128","fe80::/10","fc00::/7","ff00::/8"],"action":"reject"}]}}'
}
serve() {
    read_meta
    if [[ $INIT == systemd ]]; then
        use_seed "${CREDENTIALS_DIRECTORY:?}/seed"
        exec "$BIN" run -c stdin < <(config serve)
    elif [[ $INIT == openrc && $EUID == 0 ]]; then
        use_seed "$SEED"
        exec su-exec "$USERNAME_AT" "$BIN" run -c stdin < <(config serve)
    else err '服务启动上下文异常。'; fi
}

unit_text() {
    if [[ $INIT == openrc ]]; then
        cat <<'RC_EOF'
#!/sbin/openrc-run
description="AnyTLS Easy Bash"
supervisor=supervise-daemon
command=/bin/bash
command_args="/opt/anytls-easy/anytls.sh _serve"
respawn_delay=5
respawn_max=5
respawn_period=120
depend() {
    need net
    after firewall
}
RC_EOF
        return
    fi
    local cap=''
    if (( ACME || PORT < 1024 )); then cap=CAP_NET_BIND_SERVICE; fi
    cat <<SD_HEAD
[Unit]
Description=AnyTLS Easy Bash
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=120
StartLimitBurst=5

[Service]
Type=simple
DynamicUser=yes
StateDirectory=$NAME
StateDirectoryMode=0700
WorkingDirectory=/var/lib/$NAME
LoadCredential=seed:$SEED
SD_HEAD
    if ((!ACME)); then printf 'LoadCredential=cert:%s\nLoadCredential=key:%s\n' "$CERT" "$KEY"; fi
    cat <<SD_END
ExecStart=/bin/bash $APP _serve
Restart=on-failure
RestartSec=5
UMask=0077
LimitCORE=0
LimitNOFILE=16384
NoNewPrivileges=yes
CapabilityBoundingSet=$cap
AmbientCapabilities=$cap
PrivateDevices=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
Environment=GOMEMLIMIT=96MiB

[Install]
WantedBy=multi-user.target
SD_END
}

# Send only the v2 settings and heartbeat. Parse frame sizes, not text in padding.
verify_v2() {
    local addr=$LISTEN ok='' opts=(-quiet -verify_return_error)
    case $addr in 0.0.0.0) addr=127.0.0.1;; ::) addr=::1;; esac
    if [[ $addr == *:* ]]; then addr="[$addr]"; fi
    if is_ip "$SNI"; then opts+=(-noservername -verify_ip "$SNI"); else opts+=(-servername "$SNI" -verify_hostname "$SNI"); fi
    if [[ -n $CA ]]; then opts+=(-CAfile "$CA"); fi
    ok=$(
        {
            printf '%s' "$PASS" | openssl dgst -sha256 -binary
            printf '\x00\x00\x04\x00\x00\x00\x00\x00\x16v=2\nclient=anytls-easy'
            printf '\x08\x00\x00\x00\x00\x00\x00'
        } | timeout 3 openssl s_client -connect "$addr:$PORT" "${opts[@]}" 2>/dev/null |
        od -An -v -tu1 | awk '
        { for(k=1;k<=NF;k++) {
            pos++
            if(pos==1){tag=$k; body=""}
            if(pos==6)n=256*$k
            if(pos==7)n+=$k
            if(pos>7 && tag==10 && n<4096)body=body sprintf("%c",$k)
            if(pos>=7 && pos==7+n) {
                if(tag==10 && body ~ /(^|\n)v=2(\n|$)/)v=1
                if(tag==9)p=1
                pos=0
            }
        }} END{if(v && p)print "verified"}'
    ) || :
    [[ $ok == verified ]]
}
health() {
    local limit=23
    if ((ACME)); then limit=180; fi
    local deadline=$((SECONDS+limit))
    while ((SECONDS < deadline)); do
        if active && enabled && verify_v2; then
            say "自启已启用 ($INIT)，本机 TLS、AnyTLS v2 认证与心跳通过。"
            return 0
        fi
        sleep 1
    done
    if ((ACME)); then err '未通过 ACME 节点检查，请核对验证端口、证书和地址。'; fi
    err '未通过本机 TLS、AnyTLS 身份认证或自启检查，请核对监听地址、证书和系统服务。'
}
show_new() {
    local addr=$HOST
    if [[ $addr == *:* ]]; then addr="[$addr]"; fi
    say "请在云安全组及防火墙放行 TCP $PORT；本机自检不代表公网可达。"
    if ((COMPAT)); then
        say "兼容链接不校验服务器身份，存在中间人风险。需严格校验时请在客户端信任 $CERT 并关闭跳过验证。"
    elif ((SELF)); then
        say "自签模式：必须把服务器公有证书 $CERT 导入客户端，切勿传输私钥。"
    elif [[ -n $CA ]]; then say '使用私有 CA 时，客户端也要信任该 CA。'; fi
    printf '\n请复制并安全保存原生链接（包含新密码，仅显示一次）：\n' >/dev/tty
    printf 'anytls://%s@%s:%s/?security=tls&sni=%s&insecure=%s&allowInsecure=%s#AnyTLS-v2\n' \
        "$PASS" "$addr" "$PORT" "${SNI//:/%3A}" "$COMPAT" "$COMPAT" >/dev/tty
    unset PASS
}

cleanup() {
    local rc=$?
    trap - EXIT INT TERM HUP
    set +e
    if [[ $PHASE == install ]]; then
        if ((made_unit)); then
            svc stop >/dev/null 2>&1; svc disable >/dev/null 2>&1
            rm -f -- "$UNIT"; reload_manager
        fi
        if ((made_user)); then deluser "$USERNAME_AT" >/dev/null; fi
        if ((made_link)); then rm -f -- "$LINK"; fi
        if ((made_seed)); then rm -f -- "$SEED"; fi
        rm -f -- "$APP" "$BIN" "$META" "$ROOT/ip.crt" "$ROOT/ip.key"
        rmdir -- "$ROOT"
        say '安装未完成，已回收本次新增的服务和文件。' >&2
    elif [[ $PHASE == rotate ]]; then
        if [[ -f $SEED.backup ]]; then
            if [[ $SEED.backup -ef $SEED ]]; then rm -f -- "$SEED.backup"
            else mv -f -- "$SEED.backup" "$SEED" && svc restart; fi
        fi
        rm -f -- "$SEED.next"
        say '换密未完成，已尝试恢复原登录。' >&2
    fi
    if [[ -n $TMP && $TMP == /var/tmp/anytls-easy.* && ! -L $TMP ]]; then
        rm -f -- "$TMP/core.tar.gz" "$TMP/core"
        rmdir -- "$TMP"
    fi
    exit "$rc"
}
install_node() {
    local p
    require tar gzip ss install
    for p in "$ROOT" "$LINK" "$SD" "$RC" "$SEED" "$SEED.next" "$SEED.backup"; do
        if exists "$p"; then err "已存在 $p；拒绝覆盖。"; fi
    done
    if [[ $INIT == systemd ]]; then
        [[ $(systemctl show -p LoadState --value "$SVC") == not-found ]] || err '已存在同名服务。'
    elif id "$USERNAME_AT" >/dev/null 2>&1; then err '已存在同名系统账户。'; fi
    parse_install "$@"
    TMP=$(mktemp -d /var/tmp/anytls-easy.XXXXXXXX)
    fetch_core
    if ((AUTO_PORT)); then
        # The download could have taken long enough for a different service to bind.
        tcp_unused "$PORT" || choose_tcp
        say "本次安装随机选择 TCP $PORT。重启和换密将保留该端口。"
    fi
    [[ ! -L /etc/credstore ]] || err '凭据目录不能是链接。'
    if [[ ! -d /etc/credstore ]]; then install -d -m 700 /etc/credstore; fi
    [[ $(stat -c %u /etc/credstore) == 0 ]] && (( (8#$(stat -c %a /etc/credstore) & 022) == 0 )) || err '凭据目录权限无效。'
    for p in /opt /usr/local/bin; do if [[ ! -d $p ]]; then install -d -m 755 "$p"; fi; done
    mkdir -m 755 "$ROOT"
    PHASE=install
    install -m 755 "$TMP/core" "$BIN"
    install -m 755 "${BASH_SOURCE[0]}" "$APP"
    if ((SELF)); then make_ip_certificate; fi
    write_meta
    made_seed=1; new_seed "$SEED"; use_seed "$SEED"
    config check | "$BIN" check -c stdin >/dev/null 2>&1 || err '内核配置未通过校验，请检查证书、私钥和版本。'
    if [[ $INIT == openrc ]]; then
        adduser -S -H -D -s /sbin/nologin "$USERNAME_AT"
        made_user=1
    fi
    made_unit=1
    (set -C; unit_text >"$UNIT")
    if [[ $INIT == systemd ]]; then chmod 644 "$UNIT"; else chmod 755 "$UNIT"; fi
    ln -s "$APP" "$LINK"
    made_link=1
    reload_manager
    svc enable
    svc start
    health
    show_new
    PHASE=
}
rotate() {
    active && enabled || err '请先检查服务状态。'
    ! exists "$SEED.backup" && ! exists "$SEED.next" || err '存在未完成的换密操作，请先检查。'
    [[ -f $SEED && ! -L $SEED && $(stat -c %h "$SEED") == 1 ]] || err '凭据状态异常。'
    PHASE=rotate
    new_seed "$SEED.next"; use_seed "$SEED.next"
    ln -- "$SEED" "$SEED.backup"
    mv -f -- "$SEED.next" "$SEED"
    svc restart
    health
    show_new
    rm -- "$SEED.backup"
    PHASE=
}
uninstall_node() {
    [[ -f $UNIT && ! -L $UNIT && -L $LINK && $(readlink "$LINK") == "$APP" ]] || err '安装状态异常，拒绝删除。'
    cmp -s <(unit_text) "$UNIT" || err '服务定义已人工修改，拒绝覆盖。'
    if active; then svc stop; fi
    if enabled; then svc disable; fi
    if active; then err '进程仍在运行。'; fi
    rm -f -- "$UNIT" "$LINK"
    reload_manager
    if [[ $INIT == openrc ]]; then deluser "$USERNAME_AT"; fi
    if ((SELF)); then rm -f -- "$ROOT/ip.crt" "$ROOT/ip.key"; fi
    rm -f -- "$SEED" "$META" "$BIN" "$APP"
    rmdir "$ROOT"
    say '已卸载本工具的服务和登录凭据，保留外部证书及可能存在的 ACME 缓存。'
}
interactive() {
    local h p s crt key choice
    if [[ -e $META ]]; then
        printf 'AnyTLS v2 · 1 状态  2 重启  3 换密  4 卸载  0 退出\n' >/dev/tty
        read -r -p '请选择 [1]: ' choice </dev/tty
        case ${choice:-1} in
            1) ACTION=status;; 2) ACTION=restart;; 3) ACTION=rotate;; 4) ACTION=uninstall;;
            0) exit 0;; *) err '无效选择。';;
        esac
        if [[ $ACTION == rotate || $ACTION == uninstall ]]; then
            read -r -p '此操作会使原链接失效，输入 YES 继续: ' choice </dev/tty
            [[ $choice == YES ]] || exit 0
            ARGS=(--yes)
        fi
    else
        ACTION=install
        printf 'AnyTLS v2 · 新节点安装\n' >/dev/tty
        read -r -p '客户端连接域名或 IP: ' h </dev/tty
        read -r -p 'TCP 端口 [回车随机 10000–29999]: ' p </dev/tty
        read -r -p "证书域名 / SNI [${h}]: " s </dev/tty
        ARGS=("$h" --port "${p:-random}" --sni "${s:-$h}")
        local default=2
        if is_ip "$h" && [[ ${s:-$h} == "$h" ]]; then default=3; fi
        read -r -p "证书：1 ACME；2 已有证书；3 IP 自签直连；4 IP 自签严格校验 [$default]: " choice </dev/tty
        case ${choice:-$default} in
            1) ARGS+=(--acme);;
            3) is_ip "$h" && [[ ${s:-$h} == "$h" ]] || err '自签直连需要 IP 地址。';;
            4) ARGS+=(--strict);;
            2) read -r -p '证书链绝对路径 [留空使用 certbot 目录]: ' crt </dev/tty
               if [[ -n $crt ]]; then
                   read -r -p '私钥绝对路径: ' key </dev/tty
                   ARGS+=(--cert "$crt" --key "$key")
               fi;;
            *) err '无效选择。';;
        esac
    fi
}
main() {
    case ${1-} in
        -h|--help|help) help_text; return;;
        --ssh) remote "$@"; return;;
    esac
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    export PATH
    if [[ ${1-} == _serve ]]; then serve; exit 1; fi
    [[ $(uname -s) == Linux && $EUID == 0 ]] || err '请在 Linux 中使用 root（sudo -i）运行。'
    if [[ ${1-} == deps ]]; then dependencies; return; fi
    ACTION=${1:-}
    if [[ -z $ACTION ]]; then
        if [[ ${0##*/} == anytls ]]; then ACTION=menu
        elif exists "$META"; then ACTION=status
        else ACTION=auto; fi
    fi
    if (($#)); then shift; fi
    ARGS=("$@")
    if [[ $ACTION == auto || ( $ACTION == install && $# == 0 ) ]]; then
        if exists "$META"; then ACTION=status
        else
            [[ -t 1 ]] && ( : >/dev/tty ) 2>/dev/null || err '安装需要可显示新链接的交互终端。'
            ensure_auto_deps
            ACTION=auto
        fi
    fi
    require openssl sha256sum awk od timeout flock stat mktemp readlink cmp
    init_detect
    if [[ $ACTION == auto ]]; then auto_args "${ARGS[@]}"; ACTION=install; fi
    if [[ $ACTION == menu ]]; then [[ -t 1 ]] || err '请使用交互终端。'; interactive; fi
    set -- "${ARGS[@]}"
    exec 9>/run/anytls-easy.lock
    flock -n 9 || err '另一个安装或管理操作尚未完成。'
    trap cleanup EXIT
    trap 'exit 130' INT TERM HUP
    if [[ $ACTION == install || $ACTION == rotate ]]; then
        [[ -t 1 ]] && ( : >/dev/tty ) 2>/dev/null || err '链接只能输出至交互终端，禁止重定向。'
    fi
    if [[ $ACTION == install ]]; then install_node "$@"; return; fi
    read_meta
    case $ACTION in
        status)
            say "AnyTLS v2 · $HOST:$PORT · SNI $SNI · $INIT"
            if ((COMPAT)); then say '本地 IP 自签证书，导入链接不校验服务器身份。'; fi
            active && enabled || err '服务未运行或未开机自启。'
            say '运行中，已开机自启。';;
        restart) svc restart; active || err '重启失败。'; say '重启完成。';;
        rotate) [[ ${1-} == --yes ]] || err '换密会使原链接失效，请追加 --yes。'; rotate;;
        uninstall) [[ ${1-} == --yes ]] || err '卸载需追加 --yes。'; uninstall_node;;
        *) help_text; exit 2;;
    esac
}
main "$@"
# END-ANYTLS-EASY-1
END_ANYTLS_INSTALLER_BASH
