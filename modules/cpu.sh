#!/usr/bin/env bash

set -euo pipefail
IFS=$'\n\t'

# 权限检测
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    printf '{"error":"root required (use sudo)"}\n' >&2
    exit 5
fi

_trim() {
    local str="${1-}"
    str="${str#"${str%%[![:space:]]*}"}"
    str="${str%"${str##*[![:space:]]}"}"
    printf '%s' "$str"
}

_normalize() {
    local val
    val="$(_trim "${1-}")"
    case "$val" in
        ''|Unknown|unknown|None|'N/A'|NA|'[N/A]'|No|none|'Not Specified') printf '' ;;
        *) printf '%s' "$val" ;;
    esac
}

_json_escape() {
    local str="${1-}"
    str="${str//\\/\\\\}"
    str="${str//\"/\\\"}"
    printf '%s' "$str"
}

collect() {
    command -v lscpu >/dev/null 2>&1 || {
        printf '{"error":"lscpu not found"}\n' >&2
        exit 1
    }

    local arch='' vendor='' model=''
    local sockets=0 cores_per_socket=0 threads_per_core=1

    # 解析 lscpu 输出
    while IFS=: read -r key value; do
        [[ -z "$key" ]] && continue
        key="$(_trim "$key")"
        value="$(_trim "$value")"

        case "$key" in
            Architecture)         arch="$value" ;;
            'Vendor ID')          vendor="$value" ;;
            'Model name')         model="$value" ;;
            'Socket(s)')          sockets="$value" ;;
            'Core(s) per socket') cores_per_socket="$value" ;;
            'Thread(s) per core') threads_per_core="$value" ;;
        esac
    done < <(lscpu)

    [[ -n "$model" ]] || { printf '{"error":"cpu info unavailable"}\n' >&2; exit 1; }

    sockets=${sockets:-0}
    cores_per_socket=${cores_per_socket:-0}
    threads_per_core=${threads_per_core:-1}

    local total_cores=$(( sockets * cores_per_socket ))
    local threads_per_socket=$(( cores_per_socket * threads_per_core ))
    local total_threads=$(( sockets * threads_per_socket ))

    # 逐 socket 采集: dmidecode 提供 Socket Designation/Signature, 缺失时 fallback 到编号
    local processors='' first=1
    local i

    if command -v dmidecode >/dev/null 2>&1; then
        local dmi in_record=false sd='' fam='' sig='' pmodel='' line
        dmi="$(dmidecode -t processor 2>/dev/null || true)"

        while IFS= read -r line || [[ -n "$line" ]]; do
            line="$(_trim "$line")"

            if [[ "$line" == 'Processor Information' ]]; then
                if [[ "$in_record" == true ]]; then
                    [[ "$first" -eq 0 ]] && processors+=','
                    first=0
                    processors+="{\"socket\":\"$(_json_escape "$sd")\","
                    processors+="\"model\":\"$(_json_escape "${pmodel:-$model}")\","
                    processors+="\"family\":\"$(_json_escape "$fam")\","
                    processors+="\"signature\":\"$(_json_escape "$sig")\","
                    processors+="\"cores\":$cores_per_socket,"
                    processors+="\"threads\":$threads_per_socket}"
                fi
                in_record=true
                sd=''; fam=''; sig=''; pmodel=''
                continue
            fi

            [[ "$in_record" != true ]] && continue
            [[ -z "$line" ]] && continue

            case "$line" in
                'Socket Designation:'*) sd="$(_trim "${line#Socket Designation:}")" ;;
                Family:*)               fam="$(_normalize "${line#Family:}")" ;;
                Signature:*)            sig="$(_trim "${line#Signature:}")" ;;
                Version:*)              pmodel="$(_trim "${line#Version:}")" ;;
            esac
        done <<< "$dmi"

        # 最后一个记录
        if [[ "$in_record" == true ]]; then
            [[ "$first" -eq 0 ]] && processors+=','
            processors+="{\"socket\":\"$(_json_escape "$sd")\","
            processors+="\"model\":\"$(_json_escape "${pmodel:-$model}")\","
            processors+="\"family\":\"$(_json_escape "$fam")\","
            processors+="\"signature\":\"$(_json_escape "$sig")\","
            processors+="\"cores\":$cores_per_socket,"
            processors+="\"threads\":$threads_per_socket}"
        fi
    else
        # 无 dmidecode: 用编号 CPU1..CPU{n}
        for ((i = 1; i <= sockets; i++)); do
            [[ "$first" -eq 0 ]] && processors+=','
            first=0
            processors+="{\"socket\":\"CPU$i\","
            processors+="\"model\":\"$(_json_escape "$model")\","
            processors+="\"cores\":$cores_per_socket,"
            processors+="\"threads\":$threads_per_socket}"
        done
    fi

    printf \
        '{"vendor":"%s","model":"%s","arch":"%s","socket_count":%d,"cores":%d,"threads":%d,"processors":[%s]}\n' \
        "$(_json_escape "$vendor")" \
        "$(_json_escape "$model")" \
        "$(_json_escape "$arch")" \
        "$sockets" \
        "$total_cores" \
        "$total_threads" \
        "$processors"
}

collect
