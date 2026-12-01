#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/singbox-nowhere-test.XXXXXX")"
cleanup() { rm -rf -- "$TEST_ROOT"; }
trap cleanup EXIT

# Windows development hosts may not have jq in Git Bash. CI/Linux uses the
# system jq; JQ_EXE is an optional path for the local offline test.
if [ -n "${JQ_EXE:-}" ]; then
    PATH="$(dirname -- "$JQ_EXE"):$PATH"
fi
command -v jq >/dev/null 2>&1 || { printf 'jq is required\n' >&2; exit 1; }
command -v openssl >/dev/null 2>&1 || { printf 'openssl is required\n' >&2; exit 1; }

export SINGBOXLITE_TEST_SOURCE_ONLY=1
# Source the manager without entering its dependency installer or menu.
. "$SCRIPT_DIR/singbox.sh"

# The test uses isolated ports and does not need to inspect the host's socket
# table. Override the platform-specific probe so Windows Git Bash is quiet.
_check_port_occupied() { return 1; }

SINGBOX_DIR="$TEST_ROOT/state"
SINGBOX_BIN="$TEST_ROOT/missing-sing-box"
CONFIG_FILE="$SINGBOX_DIR/config.json"
RELAY_CONFIG_FILE="$SINGBOX_DIR/relay.json"
METADATA_FILE="$SINGBOX_DIR/metadata.json"
CLASH_YAML_FILE="$SINGBOX_DIR/clash.yaml"
YQ_BINARY="$TEST_ROOT/missing-yq"
mkdir -p "$SINGBOX_DIR"
printf '%s\n' '{"inbounds":[],"outbounds":[],"route":{"rules":[]}}' > "$CONFIG_FILE"
printf '%s\n' '{}' > "$METADATA_FILE"
printf '%s\n' '{"inbounds":[],"outbounds":[],"route":{"rules":[]}}' > "$RELAY_CONFIG_FILE"
printf '%s\n' 'proxies: []' > "$CLASH_YAML_FILE"

# The test owns the state lock so atomic helpers do not require a host flock.
export SINGBOXLITE_LOCK_HELD=1

# Reproduce the empty relay arrays that break the bundled core's merge filter.
merge_fixture="$TEST_ROOT/merge.json"
printf '%s\n' '{"inbounds":[],"outbounds":[{"type":"direct","tag":"direct"}],"route":{"rules":[],"final":"direct"},"experimental":{"items":[]}}' > "$merge_fixture"
_normalize_nowhere_merge_config_locked "$merge_fixture"
jq -e 'has("inbounds") == false and .outbounds == [{"type":"direct","tag":"direct"}] and .route == {"final":"direct"} and .experimental.items == []' "$merge_fixture" >/dev/null
before=$(cat "$merge_fixture")
_normalize_nowhere_merge_config_locked "$merge_fixture"
[ "$before" = "$(cat "$merge_fixture")" ]
_normalize_nowhere_merge_config_locked "$RELAY_CONFIG_FILE"
jq -e '. == {"route":{}}' "$RELAY_CONFIG_FILE" >/dev/null

server_ip=127.0.0.1
BATCH_MODE=true
BATCH_IP=127.0.0.1
BATCH_PORT=24443
BATCH_NOWHERE_NETWORK=tcp+udp
BATCH_SNI=nowhere.test

output=$(_add_nowhere 2>&1)
printf '%s\n' "$output" | grep -Fq 'vector://' || { printf 'Nowhere vector link was not emitted\n' >&2; exit 1; }
printf '%s\n' "$output" | grep -Fq 'Nowhere 客户端 JSON' || { printf 'Nowhere client JSON was not emitted\n' >&2; exit 1; }

tag="Batch-Nowhere-24443"
jq -e --arg tag "$tag" '.[$tag].clientConfig.tag == .[$tag].name' "$METADATA_FILE" >/dev/null
_nowhere_json localhost 10443 secret www.amd.com '' tcp 'HK-zouter' | jq -e '.tag == "HK-zouter"' >/dev/null
_nowhere_json localhost 10443 secret www.amd.com '' tcp '' | jq -e '.tag == "Nowhere-10443"' >/dev/null
jq -e --arg tag "$tag" '.inbounds[] | select(.tag == $tag) | .type == "nowhere"' "$CONFIG_FILE" >/dev/null
jq -e --arg tag "$tag" '.inbounds[] | select(.tag == $tag) | .network == ["tcp","udp"]' "$CONFIG_FILE" >/dev/null
jq -e --arg tag "$tag" '.inbounds[] | select(.tag == $tag) | .tls.enabled == true and .tls.alpn == ["now/1"] and .tls.min_version == "1.3" and .tls.max_version == "1.3"' "$CONFIG_FILE" >/dev/null

cert_path=$(jq -r --arg tag "$tag" '.inbounds[] | select(.tag == $tag) | .tls.certificate_path' "$CONFIG_FILE")
pin=$(jq -r --arg tag "$tag" '.[$tag].certificatePin' "$METADATA_FILE")
actual_pin=$(_cert_sha256_hex "$cert_path")
[ "$pin" = "$actual_pin" ] || { printf 'certificate pin mismatch\n' >&2; exit 1; }
jq -e --arg tag "$tag" '.[$tag].yaml == false and .[$tag].variant == "nowhere"' "$METADATA_FILE" >/dev/null
jq -e --arg tag "$tag" --arg pin "$pin" '.[$tag].clientConfig.type == "nowhere" and .[$tag].clientConfig.up == "mix" and .[$tag].clientConfig.down == "mix" and .[$tag].clientConfig.pin == $pin' "$METADATA_FILE" >/dev/null
jq -r --arg tag "$tag" '.[$tag].share_link' "$METADATA_FILE" | grep -Fq 'socks=127.0.0.1:1080'

_detect_main_node_variant "$tag" | grep -Fxq nowhere
_check_port_in_singbox_file "$CONFIG_FILE" 24443 tcp
_check_port_in_singbox_file "$CONFIG_FILE" 24443 udp
if _check_port_in_singbox_file "$CONFIG_FILE" 24443 tcp "$tag"; then
    printf 'excluded Nowhere tag still reported as a conflict\n' >&2
    exit 1
fi

# Rebuilding artifacts after a certificate/SNI change must refresh the pin and
# the native client configuration instead of leaving the old fingerprint.
new_cert="$SINGBOX_DIR/${tag}.replacement.pem"
new_key="$SINGBOX_DIR/${tag}.replacement.key"
_generate_self_signed_cert changed.test "$new_cert" "$new_key" >/dev/null
_atomic_modify_json "$CONFIG_FILE" '(.inbounds[] | select(.tag == $tag) | .tls.server_name) = $sni | (.inbounds[] | select(.tag == $tag) | .tls.certificate_path) = $cert | (.inbounds[] | select(.tag == $tag) | .tls.key_path) = $key' \
    --arg tag "$tag" --arg sni changed.test --arg cert "$new_cert" --arg key "$new_key"
_refresh_modified_node_artifacts "$tag" ""
new_pin=$(jq -r --arg tag "$tag" '.[$tag].certificatePin' "$METADATA_FILE")
[ "$new_pin" = "$(_cert_sha256_hex "$new_cert")" ] || { printf 'updated certificate pin mismatch\n' >&2; exit 1; }
[ "$new_pin" != "$pin" ] || { printf 'certificate pin did not change\n' >&2; exit 1; }
jq -e --arg tag "$tag" --arg pin "$new_pin" '.[$tag].clientConfig.pin == $pin and .[$tag].clientConfig.tls.server_name == "changed.test"' "$METADATA_FILE" >/dev/null

BATCH_PORT=24444
BATCH_NOWHERE_NETWORK=udp
_add_nowhere >/dev/null
jq -e '.inbounds[] | select(.tag == "Batch-Nowhere-24444") | .network == ["udp"]' "$CONFIG_FILE" >/dev/null
jq -e '."Batch-Nowhere-24444".carrier == "udp"' "$METADATA_FILE" >/dev/null

# NTP failures are cached too; force can retry without touching user settings.
(
    CONFIG_FILE="$TEST_ROOT/time-config.json"
    printf '%s\n' '{}' > "$CONFIG_FILE"
    probes=0
    reachable=false
    _time_probe_ntp() {
        probes=$((probes + 1))
        "$reachable" || return 1
        TIME_PROBE_SOURCE="$1"
        TIME_PROBE_OFFSET=0
    }
    _time_prepare_ntp_config
    [ "$probes" -eq 3 ]
    jq -e '.ntp == {enabled:false}' "$CONFIG_FILE" >/dev/null
    _time_prepare_ntp_config
    [ "$probes" -eq 3 ]
    reachable=true
    _time_prepare_ntp_config --force
    [ "$probes" -eq 4 ]
    jq -e '.ntp.enabled and .ntp.server == "time.apple.com"' "$CONFIG_FILE" >/dev/null
    _time_prepare_ntp_config
    [ "$probes" -eq 4 ]
    printf '%s\n' '{"ntp":{"enabled":false}}' > "$CONFIG_FILE"
    _time_prepare_ntp_config --force
    [ "$probes" -eq 4 ]
    jq -e '.ntp == {enabled:false}' "$CONFIG_FILE" >/dev/null
)

# Exercise same-version replacement, no-op detection and partial rollback.
(
    SCRIPT_DIR="$TEST_ROOT/local"
    remote="$TEST_ROOT/remote"
    SELF_SCRIPT_PATH="$SCRIPT_DIR/singbox.sh"
    mkdir -p "$SCRIPT_DIR" "$remote"
    printf '#!/bin/bash\nexport SCRIPT_VERSION="%s"\nSINGBOX_FIXED_VERSION="nowhere-latest"\n' "$SCRIPT_VERSION" > "$remote/singbox.sh"
    for script in advanced_relay.sh parser.sh xray_manager.sh; do
        printf '#!/bin/bash\n# Original %s\n' "$script" > "$remote/$script"
    done
    cp -- "$remote/"*.sh "$SCRIPT_DIR/"
    chmod 755 "$SCRIPT_DIR/"*.sh
    _download_bash_script_atomic() { cp -- "$remote/$3" "$2"; }
    _install_yq() { return 0; }
    report=$(_update_script_locked 2>&1)
    grep -Fq '四个脚本组件内容均无变化' <<< "$report"
    grep -Fq '固定核心目标：nowhere-latest' <<< "$report"
    printf '# Updated parser\n' >> "$remote/parser.sh"
    report=$(_update_script_locked 2>&1)
    grep -Fq '已替换组件：parser.sh' <<< "$report"
    cmp -s "$remote/parser.sh" "$SCRIPT_DIR/parser.sh"
    cp -- "$SELF_SCRIPT_PATH" "$TEST_ROOT/before-update.sh"
    printf '# Changed main\n' >> "$remote/singbox.sh"
    printf '# Changed relay\n' >> "$remote/advanced_relay.sh"
    mv() {
        if [[ "${*: -1}" == "$SCRIPT_DIR/advanced_relay.sh" ]]; then return 1; fi
        command mv "$@"
    }
    if _update_script_locked >/dev/null 2>&1; then
        printf 'script update unexpectedly succeeded\n' >&2
        exit 1
    fi
    cmp -s "$TEST_ROOT/before-update.sh" "$SELF_SCRIPT_PATH"
    grep -Fxq '# Original advanced_relay.sh' "$SCRIPT_DIR/advanced_relay.sh"
)

(
    . "$SCRIPT_DIR/xray_manager.sh"
    XRAY_CONFIG="$TEST_ROOT/xray-config.json"
    printf '%s\n' '{"inbounds":[{"tag":"vless-ws-tls-in-443"},{"tag":"xray-vless-h2-8443"}]}' > "$XRAY_CONFIG"
    [ "$(_xray_node_count)" -eq 1 ]
    if _uninstall_xray >/dev/null 2>&1; then
        printf 'uninstall unexpectedly allowed with Xray relay inbound\n' >&2
        exit 1
    fi
)

# Imported links stay offline and reject malformed credentials or query values.
parser="$SCRIPT_DIR/parser.sh"
printf '%s\n' 'vless://11111111-2222-4333-8444-555555555555@edge.test:8443?security=tls&type=ws&sni=front.test&host=front.test&path=%2Frelay' \
    | MSYS2_ARG_CONV_EXCL=/relay bash "$parser" vless-ws-tls \
    | jq -e '.server_port == 8443 and .tls.server_name == "front.test" and .transport.headers.Host == "front.test" and .transport.path == "/relay"' >/dev/null
printf '%s\n' 'https://test:fixture@proxy.test' | bash "$parser" https-proxy \
    | jq -e '.username == "test" and .server_port == 443 and .tls.enabled' >/dev/null
printf '%s\n' 'proxy.test:8080:test:fixture' | bash "$parser" https-proxy \
    | jq -e '.username == "test" and .server_port == 8080 and (has("tls") | not)' >/dev/null
ss_userinfo=$(printf '%s' '2022-blake3-aes-128-gcm:AAAAAAAAAAAAAAAAAAAAAA==' | base64)
printf 'ss://%s@proxy.test:8388\n' "$ss_userinfo" | bash "$parser" ss-2022-aes-128-gcm \
    | jq -e '.method == "2022-blake3-aes-128-gcm" and .server_port == 8388' >/dev/null
bad_ss_userinfo=$(printf '%s' '2022-blake3-aes-128-gcm:short' | base64)
if printf 'ss://%s@proxy.test:8388\n' "$bad_ss_userinfo" | bash "$parser" ss-2022-aes-128-gcm >/dev/null 2>&1; then
    printf 'parser accepted an invalid SS2022 key\n' >&2
    exit 1
fi

(
    . "$SCRIPT_DIR/advanced_relay.sh"
    RELAY_AUX_DIR="$TEST_ROOT/relay"
    MAIN_CONFIG_FILE="$RELAY_AUX_DIR/config.json"
    RELAY_CONFIG_FILE="$RELAY_AUX_DIR/relay.json"
    RELAY_XRAY_CONFIG="$RELAY_AUX_DIR/xray.json"
    RELAY_CLASH_YAML="$RELAY_AUX_DIR/clash.yaml"
    links="$RELAY_AUX_DIR/relay_links.json"
    mkdir -p "$RELAY_AUX_DIR"
    printf '%s\n' '{"inbounds":[],"outbounds":[{"tag":"direct"}],"route":{"rules":[],"final":"direct"}}' > "$MAIN_CONFIG_FILE"
    printf '%s\n' '{"inbounds":[],"outbounds":[],"route":{"rules":[]}}' > "$RELAY_CONFIG_FILE"
    fake_core() {
        [ "$1" = check ] && [ "$2" = -c ] && [ "$4" = -c ] || return 1
        jq -e 'has("inbounds") | not' "$3" >/dev/null && jq -e '. == {route:{}}' "$5" >/dev/null
    }
    # Use an executable fixture so the real -x check is exercised as well.
    SINGBOX_BIN="$RELAY_AUX_DIR/fake-core"
    export -f fake_core
    printf '#!/usr/bin/env bash\nfake_core "$@"\n' > "$SINGBOX_BIN"
    chmod 755 "$SINGBOX_BIN"
    _check_combined_config
    jq -e '.outbounds == [{tag:"direct"}] and .route == {final:"direct"}' "$MAIN_CONFIG_FILE" >/dev/null

    printf '%s\n' '{"inbounds":[{"tag":"existing"}],"outbounds":[{"tag":"direct"}],"routing":{"rules":[{"type":"field","outboundTag":"direct"}]}}' > "$RELAY_XRAY_CONFIG"
    printf '%s\n' '{}' > "$links"
    printf '%s\n' 'proxies: []' > "$RELAY_CLASH_YAML"
    cp -- "$RELAY_XRAY_CONFIG" "$RELAY_AUX_DIR/original-xray.json"
    cp -- "$links" "$RELAY_AUX_DIR/original-links.json"
    cp -- "$RELAY_CLASH_YAML" "$RELAY_AUX_DIR/original-clash.yaml"
    YQ_BINARY=false
    _network_port_conflict() { return 1; }
    _log_operation() { return 0; }
    _add_node_to_relay_yaml() { printf '%s\n' 'proxies: [test]' > "$RELAY_CLASH_YAML"; }
    _relay_xray_service() { return 0; }
    restart_attempted=false
    _relay_xray_restart_checked() { restart_attempted=true; return 1; }
    args=('{"tag":"vless-ws-tls-in-8443","port":8443}' '{"tag":"relay-out-8443"}'
        vless-ws-tls-in-8443 relay-out-8443 8443 test fixture-link '{}' vless proxy.test 443 vless-ws-tls tcp 443)
    if _create_xray_direct_relay "${args[@]}" >/dev/null 2>&1; then
        printf 'relay update unexpectedly succeeded\n' >&2
        exit 1
    fi
    [ "$restart_attempted" = true ]
    cmp -s "$RELAY_XRAY_CONFIG" "$RELAY_AUX_DIR/original-xray.json"
    cmp -s "$links" "$RELAY_AUX_DIR/original-links.json"
    cmp -s "$RELAY_CLASH_YAML" "$RELAY_AUX_DIR/original-clash.yaml"
    _relay_xray_restart_checked() { return 0; }
    _create_xray_direct_relay "${args[@]}" >/dev/null
    jq -e '.inbounds[0].tag == "existing" and .routing.rules[0].outboundTag == "relay-out-8443" and .routing.rules[1].outboundTag == "direct"' "$RELAY_XRAY_CONFIG" >/dev/null
    jq -e '."vless-ws-tls-in-8443" | .engine == "xray" and .listen_port == 8443 and .client_port == 443' "$links" >/dev/null
)

printf 'Nowhere and upstream sync source tests passed\n'
