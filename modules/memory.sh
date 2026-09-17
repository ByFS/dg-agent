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

# 过滤 Dell/OEM 内存条返回的 JEDEC 十六进制厂商编码
_normalize_vendor() {
    local val
    val="$(_normalize "${1-}")"
    if [[ "$val" =~ ^[0-9A-Fa-f]{8,}$ ]]; then
        printf ''
    else
        printf '%s' "$val"
    fi
}

# 字节数 → 可读容量 (二进制, 保留一位小数, 与内存条标称口径一致: 1024 GiB → 1.0TiB)
_fmt_capacity() {
    local bytes="${1:-0}"
    local tenths whole frac unit
    if (( bytes >= 1099511627776 )); then
        tenths=$(( (bytes * 10 + 549755813888) / 1099511627776 ))
        unit='TiB'
    elif (( bytes >= 1073741824 )); then
        tenths=$(( (bytes * 10 + 536870912) / 1073741824 ))
        unit='GiB'
    elif (( bytes >= 1048576 )); then
        tenths=$(( (bytes * 10 + 524288) / 1048576 ))
        unit='MiB'
    else
        printf '%dB' "$bytes"
        return
    fi
    whole=$(( tenths / 10 ))
    frac=$(( tenths % 10 ))
    if (( frac == 0 )); then
        printf '%d%s' "$whole" "$unit"
    else
        printf '%d.%d%s' "$whole" "$frac" "$unit"
    fi
}

# DIMM 容量 → 字节 (dmidecode 的 GB/MB 实际是 GiB/MiB)
_size_to_bytes() {
    local s="$(_trim "${1:-}")"
    local n unit
    case "$s" in
        *GB) n="${s%GB}"; unit=$((1024 ** 3)) ;;
        *MB) n="${s%MB}"; unit=$((1024 ** 2)) ;;
        *KB) n="${s%KB}"; unit=1024 ;;
        *) return ;;
    esac
    [[ "$n" =~ ^[0-9]+$ ]] || return
    printf '%s' $((n * unit))
}

_json_escape() {
    local str="${1-}"
    str="${str//\\/\\\\}"
    str="${str//\"/\\\"}"
    printf '%s' "$str"
}

collect() {
    command -v dmidecode >/dev/null 2>&1 || {
        printf '{"error":"dmidecode not found"}\n' >&2
        exit 1
    }

    local dmi_raw meminfo_raw
    dmi_raw="$(dmidecode -t memory 2>/dev/null || true)"
    meminfo_raw="$(cat /proc/meminfo 2>/dev/null || true)"

    [[ -n "$meminfo_raw" ]] || {
        printf '{"error":"meminfo unavailable"}\n' >&2
        exit 1
    }

    # 总大小和可用大小
    local total_kb avail_kb
    total_kb="$(grep -iE '^MemTotal:' <<< "$meminfo_raw" | awk '{print $2}' || echo 0)"
    avail_kb="$(grep -iE '^MemAvailable:' <<< "$meminfo_raw" | awk '{print $2}' || echo 0)"

    # 解析 DIMM 模块
    local modules_json=''
    local first=1
    local installed_bytes=0

    if grep -q 'Memory Device' <<< "$dmi_raw"; then
        local vendor model type size speed configured_speed serial
        local IFS_BAK="$IFS"
        IFS=''
        local record in_record=false

        while IFS= read -r line || [[ -n "$line" ]]; do
            line="$(_trim "$line")"

            if [[ "$line" == 'Memory Device' ]]; then
                # 输出上一个记录
                if [[ "$in_record" == true && -n "${size:-}" && "$size" =~ [0-9] ]]; then
                    [[ "$first" -eq 0 ]] && modules_json+=','
                    first=0

                    local _sb
                    _sb="$(_size_to_bytes "$size")"
                    installed_bytes=$((installed_bytes + ${_sb:-0}))

                    modules_json+="{\"vendor\":\"$(_json_escape "${vendor:-}")\","
                    modules_json+="\"model\":\"$(_json_escape "${model:-}")\","
                    modules_json+="\"type\":\"$(_json_escape "${type:-DRAM}")\","
                    modules_json+="\"capacity\":\"$(_json_escape "${size:-}")\","
                    modules_json+="\"speed\":\"$(_json_escape "${speed:-}")\","
                    modules_json+="\"configured_speed\":\"$(_json_escape "${configured_speed:-}")\","
                    modules_json+="\"serial\":\"$(_json_escape "${serial:-}")\"}"

                fi
                in_record=true
                vendor=''; model=''; type=''; size=''; speed=''; configured_speed=''; serial=''
                continue
            fi

            [[ "$in_record" != true ]] && continue
            [[ -z "$line" ]] && continue

            case "$line" in
                Size:*)
                    size="$(_trim "${line#Size:}")"
                    size="${size// /}"
                    ;;
                Manufacturer:*)
                    vendor="$(_normalize_vendor "${line#Manufacturer:}")"
                    ;;
                'Part Number:'*)
                    model="$(_normalize "${line#Part Number:}")"
                    ;;
                Type:*)
                    type="$(_normalize "${line#Type:}")"
                    [[ -z "$type" || "$type" == 'Unknown' ]] && type='DRAM'
                    ;;
                Speed:*)
                    speed="$(_trim "${line#Speed:}")"
                    speed="${speed// /}"
                    ;;
                'Configured Memory Speed:'*|'Configured Clock Speed:'*)
                    configured_speed="$(_trim "${line#*:}")"
                    configured_speed="${configured_speed// /}"
                    ;;
                'Serial Number:'*)
                    serial="$(_normalize "${line#Serial Number:}")"
                    ;;
            esac
        done <<< "$dmi_raw"

        # 最后一个记录
        if [[ "$in_record" == true && -n "${size:-}" && "$size" =~ [0-9] ]]; then
            [[ "$first" -eq 0 ]] && modules_json+=','
            local _sb
            _sb="$(_size_to_bytes "$size")"
            installed_bytes=$((installed_bytes + ${_sb:-0}))

            modules_json+="{\"vendor\":\"$(_json_escape "${vendor:-}")\","
            modules_json+="\"model\":\"$(_json_escape "${model:-}")\","
            modules_json+="\"type\":\"$(_json_escape "${type:-DRAM}")\","
            modules_json+="\"capacity\":\"$(_json_escape "${size:-}")\","
            modules_json+="\"speed\":\"$(_json_escape "${speed:-}")\","
            modules_json+="\"serial\":\"$(_json_escape "${serial:-}")\"}"
        fi

        IFS="$IFS_BAK"
    fi

    # total: 优先用 DIMM 容量求和 (理论装机容量, 16x64GiB -> 1024GiB);
    # dmidecode 不可用或未解析到模块时回退 MemTotal (内核可用内存, 小于物理总量)
    local total_out
    if (( installed_bytes > 0 )); then
        total_out="$(_fmt_capacity "$installed_bytes")"
    else
        total_out="$(_fmt_capacity "$((total_kb * 1024))")"
    fi

    printf \
        '{"total":"%s","available":"%s","modules":[%s]}\n' \
        "$total_out" \
        "$(_fmt_capacity "$((avail_kb * 1024))")" \
        "$modules_json"
}

collect
