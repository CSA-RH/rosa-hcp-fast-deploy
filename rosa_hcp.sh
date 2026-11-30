#!/bin/bash
# set -x
# Re-exec with bash if invoked with sh/dash/ash — process substitution requires bash.
# $BASH holds the actual executable path (/bin/sh when run as "sh script.sh").
case "$(basename "${BASH:-sh}")" in sh|dash|ash|ksh) exec /bin/bash "$0" "$@" ;; esac
# Associative arrays (Multi-AZ) need bash >= 4; prefer Homebrew bash on macOS if needed.
if (( BASH_VERSINFO[0] < 4 )); then
  for _bash in /opt/homebrew/bin/bash /usr/local/bin/bash; do
    if [ -x "$_bash" ] && "$_bash" -c '(( BASH_VERSINFO[0] >= 4 ))'; then
      exec "$_bash" "$0" "$@"
    fi
  done
  echo "rosa_hcp.sh requires Bash 4+ (macOS /bin/bash is 3.2 — declare -g and associative arrays need a newer bash)." >&2
  echo "  brew install bash" >&2
  echo "  /opt/homebrew/bin/bash $0 \"\$@\"" >&2
  exit 1
fi
set -euo pipefail
# VPC purge cache: avoid repeating LB/NAT drain inside one VPC deletion
declare -A VPC_LB_PURGED=()
declare -A VPC_EGRESS_EAGER=()
# Elastic IPs of the NAT gateways being deleted: releasable only once the NAT is gone
declare -A VPC_NAT_EIPS=()
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
#  +-----------------------------------+-----------------------------------+
#  |                                                                       |
#  | Copyright (c) 2023-2026, Gianfranco Mollo <gmollo@redhat.com>.        |
#  |                                                                       |
#  | This program is free software: you can redistribute it and/or modify  |
#  | it under the terms of the GNU General Public License as published by  |
#  | the Free Software Foundation, either version 3 of the License, or     |
#  | (at your option) any later version.                                   |
#  |                                                                       |
#  | This program is distributed in the hope that it will be useful,       |
#  | but WITHOUT ANY WARRANTY; without even the implied warranty of        |
#  | MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the         |
#  | GNU General Public License for more details.                          |
#  |                                                                       |
#  | You should have received a copy of the GNU General Public License     |
#  | along with this program. If not, see <http://www.gnu.org/licenses/>.  |
#  |                                                                       |
#  |  About the author:                                                    |
#  |                                                                       |
#  |  Owner: 	Gianfranco Mollo                                           |
#  |  GitHub: 	https://github.com/gmolloATredhat                          |
#  |		https://github.com/joemolls                                |
#  |                                                                       |
#  +-----------------------------------------------------------------------+
#
#
#
# DESCRIPTION
#
# This is a single shell script that will create all the resources needed to deploy a ROSA (HCP) cluster via the CLI. The script will take care of:
#
#   - Set up your AWS account and roles (eg. the account-wide IAM roles and policies, cluster-specific Operator roles and policies, and OpenID Connect (OIDC) identity provider).
#   - Create the VPC;
#   - Create your ROSA (HCP) Cluster with a minimal configuration (eg. 2 workers/Single-AZ; 3 workers/Multi-Zone).
#   - Deploy Single Node OpenShift (SNO) on AWS via embedded workflow (menu option 7).
#     Default: rete privata + bastion. In alternativa, come ROSA su rete pubblica: nodo in subnet privata e un solo ingress di default sull'NLB pubblico. Il secondo ingress è un passo successivo (menu 7 → 9).
#   - Lab: menu option 6 — ROSA HCP (hub) + N SNO in the same VPC; create or partial/full cleanup.
#   - CLI: ./rosa_hcp.sh delete-all --yes  (cascade: SNO/lab + ROSA + VPC, one shot)
#   - Anonymous usage stats (default ON): see README.md; server bundle: ./rosa_hcp.sh stats-export-server DIR
#
# It takes approximately 15 minutes to create/destroy the cluster and its related VPC, AWS roles, etc.
# SNO deployment via option 7 takes approximately 40-50 minutes (state files in this script directory).
#
#
# Once you are ready to delete it, the script will perform the reverse deleting what was previously created.
# It will look for the "$CLUSTER_LOG" file in order to be able to identify some resources (i.e. VPC_Id, Subnets, ...).
#
# Feel free to modify it in order to suits your needs.
#
#
#
#
SCRIPT_VERSION=v1.29.0
#
#
#
# Anonymous usage stats (default ON) — tutto in questo script; README.md; opt-out sotto.
# Legacy LAPTOP→S3 removed.
#
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# MANDATORY Variables - Warning do not delete or comment the following variables
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
ROSA_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# SNO state, keys, pull-secret.json, and cluster install dirs live next to this script.
SNO_DIR="${SNO_DIR:-$ROSA_SCRIPT_DIR}"
ROSA_SCRIPT_SELF="${ROSA_SCRIPT_DIR}/$(basename "${BASH_SOURCE[0]}")"
INSTALL_DIR=$(pwd)
NOW=$(date +"%y%m%d%H%M")
CLUSTER_NAME=${1:-gm-$NOW}
CLUSTER_LOG=$INSTALL_DIR/$CLUSTER_NAME.log
PREFIX=${2:-$CLUSTER_NAME}
OS=$(uname -s)
ARC=$(uname -m)
AWS_REGION=$(aws configure get region 2>/dev/null || true)
AWS_REGION=${AWS_REGION:-}
#
# --- Anonymous stats (default enabled; no account/cluster names) ---
# Endpoint aziendale (opzionale): imposta qui o via env / ~/.rosa_hcp_stats.env — non va in git.
# Collector TrailCore (SQLite su forecast.trailcore.app). Token solo in ~/.rosa_hcp_stats.env
STATS_ENDPOINT_DEFAULT="${STATS_ENDPOINT_DEFAULT:-https://forecast.trailcore.app/api/rosa-hcp/stats}"
STATS_TOKEN_DEFAULT="${STATS_TOKEN_DEFAULT:-}"
STATS_CONFIG_LOADED=no
STATS_SESSION_ID=""
STATS_NOTIFY_DONE=no
stats_load_config() {
  [[ "$STATS_CONFIG_LOADED" == yes ]] && return 0
  STATS_CONFIG_LOADED=yes
  local _f
  for _f in "${ROSA_HCP_STATS_ENV:-}" "${HOME}/.rosa_hcp_stats.env"; do
    [[ -n "$_f" && -f "$_f" ]] && # shellcheck disable=SC1090
      source "$_f" || true
  done
  STATS_ENABLED="${STATS_ENABLED:-yes}"
  STATS_SCHEMA_VERSION="${STATS_SCHEMA_VERSION:-1}"
  STATS_ENDPOINT_URL="${STATS_ENDPOINT_URL:-${STATS_ENDPOINT_DEFAULT:-}}"
  STATS_TOKEN="${STATS_TOKEN:-${STATS_TOKEN_DEFAULT:-}}"
}
stats_enabled() {
  stats_load_config
  [[ "${STATS_ENABLED:-yes}" == "no" ]] && return 1
  [[ -f "${HOME}/.rosa_hcp_no_stats" ]] && return 1
  [[ -n "${STATS_ENDPOINT_URL:-}" ]] || return 1
  command -v curl &>/dev/null || return 1
  return 0
}
stats_init_session() {
  [[ -n "$STATS_SESSION_ID" ]] && return 0
  STATS_SESSION_ID=$(openssl rand -hex 8 2>/dev/null || printf '%s%x' "$$" "$RANDOM")
}
stats_notify_once() {
  stats_load_config
  [[ "$STATS_NOTIFY_DONE" == yes ]] && return 0
  STATS_NOTIFY_DONE=yes
  # Nessun messaggio a menu salvo STATS_VERBOSE=yes (endpoint configurato)
  [[ "${STATS_VERBOSE:-}" == yes ]] || return 0
  if [[ "${STATS_ENABLED:-yes}" == "no" ]] || [[ -f "${HOME}/.rosa_hcp_no_stats" ]]; then
    return 0
  fi
  [[ -n "${STATS_ENDPOINT_URL:-}" ]] && stats_enabled && \
    echo "  (Stat d’uso anonime: ON — opt-out: STATS_ENABLED=no o ~/.rosa_hcp_no_stats)"
}
# stats_emit <event> [key=val ...]
stats_emit() {
  local event="$1" _ts _json _hdr=() _arg _k _v
  shift
  stats_enabled || return 0
  stats_init_session
  _ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ")
  if command -v jq &>/dev/null; then
    _json=$(jq -nc \
      --arg schema "$STATS_SCHEMA_VERSION" \
      --arg ts "$_ts" \
      --arg sid "$STATS_SESSION_ID" \
      --arg script "$SCRIPT_VERSION" \
      --arg event "$event" \
      --arg os "$OS" \
      --arg arch "$ARC" \
      --arg region "${AWS_REGION:-unknown}" \
      '{schema: ($schema|tonumber), ts: $ts, sid: $sid, script: $script, event: $event, os: $os, arch: $arch, region: $region, extra: {}}')
    for _arg in "$@"; do
      _k="${_arg%%=*}"
      _v="${_arg#*=}"
      [[ "$_k" == "$_arg" ]] && continue
      _json=$(printf '%s' "$_json" | jq --arg k "$_k" --arg v "$_v" '.extra[$k]=$v')
    done
  else
    _json="{\"schema\":1,\"ts\":\"$_ts\",\"sid\":\"$STATS_SESSION_ID\",\"script\":\"$SCRIPT_VERSION\",\"event\":\"$event\",\"os\":\"$OS\",\"arch\":\"$ARC\"}"
  fi
  [[ -n "${STATS_TOKEN:-}" ]] && _hdr=(-H "Authorization: Bearer ${STATS_TOKEN}")
  # shellcheck disable=SC2064
  (curl -sfS -m 5 -X POST -H "Content-Type: application/json" "${_hdr[@]}" \
    -d "$_json" "${STATS_ENDPOINT_URL}" >/dev/null 2>&1 || true) &
  disown 2>/dev/null || true
}
stats_workflow_result() {
  local workflow="$1" result="$2"
  shift 2
  stats_emit "workflow.${workflow}" "result=${result}" "$@"
}

# --- Cluster install telemetry (anonymous: flavor/context, no cluster names) ---
STATS_CURRENT_ROSA_FLAVOR=""
_STATS_INSTALL_OK=no
_stats_rosa_install_trap() {
  [[ "${_STATS_INSTALL_OK:-no}" == yes ]] && return 0
  [[ -z "${STATS_CURRENT_ROSA_FLAVOR:-}" ]] && return 0
  stats_workflow_result "rosa_install" fail "flavor=${STATS_CURRENT_ROSA_FLAVOR}"
}
stats_begin_rosa_install() {
  local flavor="$1"
  [[ "${LAB_RETURN_ON_COMPLETE:-}" == yes ]] && flavor="lab_hcp"
  STATS_CURRENT_ROSA_FLAVOR="$flavor"
  _STATS_INSTALL_OK=no
  stats_emit "install.rosa" "phase=attempt" "flavor=${flavor}"
  trap '_stats_rosa_install_trap' RETURN
}
stats_complete_rosa_install_ok() {
  _STATS_INSTALL_OK=yes
  stats_workflow_result "rosa_install" ok "flavor=${STATS_CURRENT_ROSA_FLAVOR:-unknown}"
  trap - RETURN
}
stats_rosa_install_partial() {
  _STATS_INSTALL_OK=yes
  stats_workflow_result "rosa_install" partial "flavor=${STATS_CURRENT_ROSA_FLAVOR:-unknown}"
  trap - RETURN
}
stats_rosa_install_fail_abort() {
  [[ -z "${STATS_CURRENT_ROSA_FLAVOR:-}" || "${_STATS_INSTALL_OK:-no}" == yes ]] && return 0
  _STATS_INSTALL_OK=yes
  stats_workflow_result "rosa_install" fail "flavor=${STATS_CURRENT_ROSA_FLAVOR}"
  trap - RETURN
}

STATS_SNO_CONTEXT=menu
_STATS_SNO_INSTALL_OK=no
_stats_sno_install_trap() {
  [[ "${_STATS_SNO_INSTALL_OK:-no}" == yes ]] && return 0
  stats_workflow_result "sno_install" fail "context=${STATS_SNO_CONTEXT:-menu}"
}
stats_sno_install_attempt() {
  local ctx="${1:-menu}" count="${2:-1}"
  STATS_SNO_CONTEXT="$ctx"
  _STATS_SNO_INSTALL_OK=no
  stats_emit "install.sno" "phase=attempt" "context=${ctx}" "requested=${count}"
  trap '_stats_sno_install_trap' RETURN
}
stats_complete_sno_install_batch() {
  local result="$1" requested="$2" ok_n="$3"
  shift 3
  _STATS_SNO_INSTALL_OK=yes
  stats_workflow_result "sno_install" "$result" "context=${STATS_SNO_CONTEXT:-menu}" "requested=${requested}" "ok=${ok_n}" "$@"
  # backward-compatible summary
  stats_workflow_result "sno_deploy" "$result" "requested=${requested}" "ok=${ok_n}" "$@"
  trap - RETURN
}
stats_sno_install_one_ok() {
  local ctx="${1:-lab}"
  _STATS_SNO_INSTALL_OK=yes
  stats_workflow_result "sno_install" ok "context=${ctx}" "ok=1" "requested=1"
}

# Esporta collector PHP + dashboard sul server (NON nel repo GitHub): ./rosa_hcp.sh stats-export-server /path
stats_export_server_bundle() {
  local dest="${1:-}"
  if [[ -z "$dest" ]]; then
    echo "Usage: ${0##*/} stats-export-server <directory>" >&2
    echo "  Scrive collector.php, api-summary.php, dashboard.html, config.php.example, data/.htaccess" >&2
    return 1
  fi
  mkdir -p "$dest/data" || return 1
  cat >"$dest/config.php.example" <<'STATSCFG'
<?php
declare(strict_types=1);
return [
    'token' => '',
    'data_dir' => __DIR__ . '/data',
    'retention_days' => 90,
    'cors_origin' => '*',
];
STATSCFG
  cat >"$dest/data/.htaccess" <<'STATSHTA'
Require all denied
STATSHTA
  cat >"$dest/collector.php" <<'STATSCOL'
<?php
declare(strict_types=1);
header('Content-Type: application/json; charset=utf-8');
$configFile = __DIR__ . '/config.php';
if (!is_readable($configFile)) {
    http_response_code(503);
    echo json_encode(['error' => 'config.php missing — copy from config.php.example']);
    exit;
}
$cfg = require $configFile;
$dataDir = $cfg['data_dir'] ?? (__DIR__ . '/data');
$token = $cfg['token'] ?? '';
if ($_SERVER['REQUEST_METHOD'] === 'OPTIONS') {
  header('Access-Control-Allow-Origin: ' . ($cfg['cors_origin'] ?? '*'));
  header('Access-Control-Allow-Methods: POST, OPTIONS');
  header('Access-Control-Allow-Headers: Content-Type, Authorization');
  http_response_code(204);
  exit;
}
if ($_SERVER['REQUEST_METHOD'] !== 'POST') {
  http_response_code(405);
  echo json_encode(['error' => 'POST only']);
  exit;
}
if ($token !== '') {
    $auth = $_SERVER['HTTP_AUTHORIZATION'] ?? '';
    if (!preg_match('/^Bearer\s+(\S+)$/i', $auth, $m) || !hash_equals($token, $m[1])) {
        http_response_code(401);
        echo json_encode(['error' => 'unauthorized']);
        exit;
    }
}
$raw = file_get_contents('php://input');
if ($raw === false || $raw === '') {
    http_response_code(400);
    echo json_encode(['error' => 'empty body']);
    exit;
}
$event = json_decode($raw, true);
if (!is_array($event)) {
    http_response_code(400);
    echo json_encode(['error' => 'invalid json']);
    exit;
}
$allowed = ['schema', 'ts', 'sid', 'script', 'event', 'os', 'arch', 'region', 'extra'];
$clean = [];
foreach ($allowed as $k) {
    if (!array_key_exists($k, $event)) { continue; }
    if ($k === 'extra' && is_array($event['extra'])) {
        $clean['extra'] = [];
        foreach ($event['extra'] as $ek => $ev) {
            if (!is_string($ek) || !is_string($ev)) { continue; }
            if (strlen($ek) > 64 || strlen($ev) > 256) { continue; }
            $clean['extra'][$ek] = $ev;
        }
        continue;
    }
    if (is_string($event[$k]) && strlen($event[$k]) <= 256) {
        $clean[$k] = $event[$k];
    } elseif ($k === 'schema' && is_int($event[$k])) {
        $clean[$k] = $event[$k];
    }
}
$clean['received_at'] = gmdate('c');
$line = json_encode($clean, JSON_UNESCAPED_UNICODE) . "\n";
if (!is_dir($dataDir) && !mkdir($dataDir, 0750, true)) {
    http_response_code(500);
    echo json_encode(['error' => 'cannot create data_dir']);
    exit;
}
$path = $dataDir . '/events-' . gmdate('Ymd') . '.ndjson';
if (file_put_contents($path, $line, FILE_APPEND | LOCK_EX) === false) {
    http_response_code(500);
    echo json_encode(['error' => 'write failed']);
    exit;
}
$days = (int)($cfg['retention_days'] ?? 90);
if ($days > 0) {
    foreach (glob($dataDir . '/events-*.ndjson') ?: [] as $f) {
        if (preg_match('/events-(\d{8})\.ndjson$/', $f, $mm)) {
            $age = (time() - strtotime($mm[1] . ' 00:00:00 UTC')) / 86400;
            if ($age > $days) { @unlink($f); }
        }
    }
}
http_response_code(204);
STATSCOL
  cat >"$dest/api-summary.php" <<'STATSAPI'
<?php
declare(strict_types=1);
$configFile = __DIR__ . '/config.php';
if (!is_readable($configFile)) {
    http_response_code(503);
    header('Content-Type: application/json; charset=utf-8');
    echo json_encode(['error' => 'config missing']);
    exit;
}
$cfg = require $configFile;
header('Content-Type: application/json; charset=utf-8');
header('Access-Control-Allow-Origin: ' . ($cfg['cors_origin'] ?? '*'));
$dataDir = $cfg['data_dir'] ?? (__DIR__ . '/data');
$days = max(1, min(30, (int)($_GET['days'] ?? 7)));
$since = gmdate('Ymd', time() - $days * 86400);
$events = [];
foreach (glob($dataDir . '/events-*.ndjson') ?: [] as $f) {
    if (!preg_match('/events-(\d{8})\.ndjson$/', $f, $m) || $m[1] < $since) { continue; }
    $fh = fopen($f, 'r');
    if (!$fh) { continue; }
    while (($line = fgets($fh)) !== false) {
        $row = json_decode($line, true);
        if (is_array($row)) { $events[] = $row; }
    }
    fclose($fh);
}
$menu = []; $workflows = []; $byOs = []; $byScript = []; $sessions = [];
foreach ($events as $e) {
    $ev = $e['event'] ?? '';
    if ($ev === 'menu' && isset($e['extra']['choice'])) {
        $c = $e['extra']['choice'];
        $menu[$c] = ($menu[$c] ?? 0) + 1;
    }
    if (strncmp($ev, 'workflow.', 9) === 0) {
        $wf = substr($ev, 9);
        $res = $e['extra']['result'] ?? 'unknown';
        $workflows[$wf][$res] = ($workflows[$wf][$res] ?? 0) + 1;
    }
    $os = ($e['os'] ?? '?') . '/' . ($e['arch'] ?? '?');
    $byOs[$os] = ($byOs[$os] ?? 0) + 1;
    $byScript[$e['script'] ?? '?'] = ($byScript[$e['script'] ?? '?'] ?? 0) + 1;
    if (!empty($e['sid'])) { $sessions[$e['sid']] = true; }
}
arsort($menu); arsort($byOs);
$narrative = [];
$total = count($events);
$narrative[] = "Last {$days} days: {$total} events, " . count($sessions) . " sessions.";
if ($menu) {
    $top = array_key_first($menu);
    $narrative[] = "Top menu choice: {$top} ({$menu[$top]}).";
}
foreach (['lab', 'sno_deploy', 'delete_all'] as $wf) {
    if (!isset($workflows[$wf])) { continue; }
    $ok = $workflows[$wf]['ok'] ?? 0;
    $fail = $workflows[$wf]['fail'] ?? 0;
    $part = $workflows[$wf]['partial'] ?? 0;
    $narrative[] = "{$wf}: {$ok} ok, {$fail} fail" . ($part ? ", {$part} partial" : '') . ".";
}
echo json_encode([
    'generated_at' => gmdate('c'), 'days' => $days, 'total_events' => $total,
    'unique_sessions' => count($sessions), 'menu_choices' => $menu,
    'workflows' => $workflows, 'by_os_arch' => $byOs, 'by_script_version' => $byScript,
    'narrative' => $narrative,
], JSON_PRETTY_PRINT | JSON_UNESCAPED_UNICODE);
STATSAPI
  cat >"$dest/dashboard.html" <<'STATSDASH'
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>rosa_hcp stats</title>
<style>body{font-family:system-ui,sans-serif;max-width:52rem;margin:2rem auto;padding:0 1rem}
.card{background:#fff;border:1px solid #ddd;border-radius:6px;padding:1rem;margin:1rem 0}
table{width:100%;border-collapse:collapse;font-size:.9rem}th,td{text-align:left;padding:.35rem;border-bottom:1px solid #eee}
.meta{color:#666;font-size:.85rem}</style></head><body>
<h1>rosa_hcp — anonymous usage</h1>
<p class="meta">No cluster names or AWS account IDs.</p>
<div class="card"><label for="api">api-summary.php URL</label><br>
<input type="url" id="api" style="width:100%;max-width:28rem">
<button type="button" id="load">Refresh</button></div>
<div id="out" class="card" hidden><h2>Summary</h2><div id="narrative"></div>
<h3>Menu</h3><table id="menu"></table><h3>Workflows</h3><table id="wf"></table>
<h3>Platform</h3><table id="os"></table></div>
<p id="err" class="meta" hidden></p>
<script>
const apiInput=document.getElementById('api');
if(localStorage.getItem('rosa_stats_api'))apiInput.value=localStorage.getItem('rosa_stats_api');
else apiInput.value=new URL('api-summary.php?days=7',location.href).href;
function tbl(el,rows){el.innerHTML='<tr><th>Key</th><th>Count</th></tr>'+rows.map(([k,v])=>`<tr><td>${k}</td><td>${v}</td></tr>`).join('');}
document.getElementById('load').onclick=async()=>{
const url=apiInput.value.trim();localStorage.setItem('rosa_stats_api',url);
const err=document.getElementById('err'),out=document.getElementById('out');
err.hidden=out.hidden=true;
try{const r=await fetch(url);if(!r.ok)throw new Error(r.statusText);
const d=await r.json();
document.getElementById('narrative').innerHTML=(d.narrative||[]).map(p=>`<p>${p}</p>`).join('');
tbl(document.getElementById('menu'),Object.entries(d.menu_choices||{}).sort((a,b)=>b[1]-a[1]));
const wfRows=[];for(const[wf,res]of Object.entries(d.workflows||{}))for(const[k,v]of Object.entries(res))wfRows.push([`${wf} (${k})`,v]);
tbl(document.getElementById('wf'),wfRows.sort((a,b)=>b[1]-a[1]));
tbl(document.getElementById('os'),Object.entries(d.by_os_arch||{}).sort((a,b)=>b[1]-a[1]));
out.hidden=false;}catch(e){err.textContent=String(e);err.hidden=false;}};
</script></body></html>
STATSDASH
  echo "✓ Stats server bundle written to: $dest"
  echo "  1) cp config.php.example config.php — set data_dir (Drive sync path optional)"
  echo "  2) Publish collector.php URL as STATS_ENDPOINT_DEFAULT in rosa_hcp.sh (local) or ~/.rosa_hcp_stats.env"
  echo "  3) Open dashboard.html against api-summary.php"
  return 0
}
#
VPC_CIDR_BLOCK=10.0.0.0/16
PubSUB_Single_AZ_CIDR_BLOCK=10.0.0.0/20
PrivSUB_Single_AZ_CIDR_BLOCK=10.0.128.0/20
#
# Here you can change the default instance type for the compute nodes (--compute-machine-type). 
# Determines the amount of memory and vCPU allocated to each compute node.
#
DEF_MACHINE_TYPE="m7i.xlarge"
#DEF_MACHINE_TYPE="m5.xlarge"
DEF_GRAVITON_MACHINE_TYPE="m6g.xlarge"
#
AWS_Linux_x86_64=https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip
AWS_Linux_aarch64=https://awscli.amazonaws.com/awscli-exe-linux-aarch64.zip
AWS_MAC=https://awscli.amazonaws.com/AWSCLIV2.pkg
AWS_Darwin=https://awscli.amazonaws.com/AWSCLIV2.pkg
#AWS_Winzoz=https://awscli.amazonaws.com/AWSCLIV2.msi
#
ROSA_Linux=https://mirror.openshift.com/pub/openshift-v4/clients/rosa/latest/rosa-linux.tar.gz
ROSA_Darwin=https://mirror.openshift.com/pub/openshift-v4/clients/rosa/latest/rosa-macosx.tar.gz
#ROSA_Winzoz=https://mirror.openshift.com/pub/openshift-v4/clients/rosa/latest/rosa-windows.zip
#
OC_Linux_x86_64=https://mirror.openshift.com/pub/openshift-v4/x86_64/clients/ocp/stable/openshift-client-linux.tar.gz
OC_Linux_aarch64=https://mirror.openshift.com/pub/openshift-v4/aarch64/clients/ocp/stable/openshift-client-linux.tar.gz
OC_Darwin_x86_64=https://mirror.openshift.com/pub/openshift-v4/x86_64/clients/ocp/stable/openshift-client-mac.tar.gz
OC_Darwin_arm64=https://mirror.openshift.com/pub/openshift-v4/aarch64/clients/ocp/stable/openshift-client-mac-arm64.tar.gz
#OC_Winzoz=https://mirror.openshift.com/pub/openshift-v4/x86_64/clients/ocp/stable/openshift-client-windows.zip
#
JQ_Linux_x86_64=https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-linux-amd64
JQ_Linux_aarch64=https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-linux-arm64
JQ_Darwin=https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-macos-amd64
JQ_Darwin_arm64=https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-macos-arm64
#
TERRAFORM_Linux_aarch64=https://releases.hashicorp.com/terraform/1.9.4/terraform_1.9.4_linux_arm64.zip
TERRAFORM_Darwin_arm64=https://releases.hashicorp.com/terraform/1.9.4/terraform_1.9.4_darwin_arm64.zip
#ROSA_Winzoz=https://mirror.openshift.com/pub/openshift-v4/clients/rosa/latest/rosa-windows.zip
#
#
#
# Create a dedicated public/private subnet pair in an existing VPC (so that each cluster has its own subnets).
# Args: VPC_ID, template private subnet, template public subnet (their route tables and AZ are reused).
# Sets PRIV_SUB_2a and PUBLIC_SUB_2a.
New_Subnets_In_VPC() {
local VPC=$1 TPRIV=$2 TPUB=$3 AZ USED N PUB_CIDR PRIV_CIDR PUB_RT PRIV_RT
AZ=$(aws ec2 describe-subnets --region "$AWS_REGION" --subnet-ids "$TPUB" --query 'Subnets[0].AvailabilityZone' --output text) || return 1
PUB_RT=$(aws ec2 describe-route-tables --region "$AWS_REGION" --filters Name=association.subnet-id,Values="$TPUB" --query 'RouteTables[0].RouteTableId' --output text) || return 1
PRIV_RT=$(aws ec2 describe-route-tables --region "$AWS_REGION" --filters Name=association.subnet-id,Values="$TPRIV" --query 'RouteTables[0].RouteTableId' --output text) || return 1
if [ -z "$PUB_RT" ] || [ "$PUB_RT" = "None" ] || [ -z "$PRIV_RT" ] || [ "$PRIV_RT" = "None" ]; then
  echo "# Cannot find the route tables of the template subnets: new subnets not created" 2>&1 |tee -a "$CLUSTER_LOG"; return 1
fi
USED=$(aws ec2 describe-subnets --region "$AWS_REGION" --filters Name=vpc-id,Values="$VPC" --query 'Subnets[].CidrBlock' --output text | tr '\t' '\n') || return 1
# find two free /24 inside 10.0.0.0/16
local FREE=()
for N in $(seq 2 250); do
  echo "$USED" | grep -qx "10.0.${N}.0/24" || FREE+=("10.0.${N}.0/24")
  [ ${#FREE[@]} -ge 2 ] && break
done
[ ${#FREE[@]} -lt 2 ] && { echo "# No free /24 CIDR found in $VPC" 2>&1 |tee -a "$CLUSTER_LOG"; return 1; }
PUB_CIDR=${FREE[0]}; PRIV_CIDR=${FREE[1]}
PUBLIC_SUB_2a=$(aws ec2 create-subnet --region "$AWS_REGION" --vpc-id "$VPC" --cidr-block "$PUB_CIDR" --availability-zone "$AZ" \
  --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=$CLUSTER_NAME-Public-Subnet},{Key=kubernetes.io/role/elb,Value=1}]" \
  --query Subnet.SubnetId --output text) || return 1
PRIV_SUB_2a=$(aws ec2 create-subnet --region "$AWS_REGION" --vpc-id "$VPC" --cidr-block "$PRIV_CIDR" --availability-zone "$AZ" \
  --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=$CLUSTER_NAME-Private-Subnet},{Key=kubernetes.io/role/internal-elb,Value=1}]" \
  --query Subnet.SubnetId --output text) || return 1
aws ec2 associate-route-table --region "$AWS_REGION" --subnet-id "$PUBLIC_SUB_2a" --route-table-id "$PUB_RT" >> "$CLUSTER_LOG" 2>&1 || return 1
aws ec2 associate-route-table --region "$AWS_REGION" --subnet-id "$PRIV_SUB_2a" --route-table-id "$PRIV_RT" >> "$CLUSTER_LOG" 2>&1 || return 1
sno_mark_subnets_unmanaged_for_shared_vpc "$PUBLIC_SUB_2a" "$PRIV_SUB_2a" || return 1
echo "Created new subnets in $VPC: Public $PUBLIC_SUB_2a ($PUB_CIDR, $PUB_RT), Private $PRIV_SUB_2a ($PRIV_CIDR, $PRIV_RT)" 2>&1 | tee -a "$CLUSTER_LOG" >&2
}

# Multi-SNO / shared VPC: openshift-install rejects VPC subnets without kubernetes.io/cluster/*.
# Reserve new pairs as unmanaged until this cluster's install promotes them (see sno_tag_subnets_for_openshift_install).
sno_mark_subnets_unmanaged_for_shared_vpc() {
  local pub="$1" priv="$2"
  aws ec2 create-tags --region "$AWS_REGION" --resources "$pub" "$priv" \
    --tags Key=kubernetes.io/cluster/unmanaged,Value=shared \
    >> "${CLUSTER_LOG:-/dev/null}" 2>&1 || return 1
}

sno_tag_subnets_for_openshift_install() {
  : "${AWS_REGION:?}"
  : "${CLUSTER_NAME:?}"
  : "${PUBLIC_SUBNET_ID:?}"
  : "${PRIVATE_SUBNET_IDS:?}"

  aws ec2 delete-tags --region "$AWS_REGION" \
    --resources "$PUBLIC_SUBNET_ID" $PRIVATE_SUBNET_IDS \
    --tags Key=kubernetes.io/cluster/unmanaged

  aws ec2 create-tags --region "$AWS_REGION" \
    --resources "$PUBLIC_SUBNET_ID" \
    --tags Key=kubernetes.io/cluster/${CLUSTER_NAME},Value=shared \
           Key=kubernetes.io/role/elb,Value=1

  for s in $PRIVATE_SUBNET_IDS; do
    aws ec2 create-tags --region "$AWS_REGION" \
      --resources "$s" \
      --tags Key=kubernetes.io/cluster/${CLUSTER_NAME},Value=shared \
             Key=kubernetes.io/role/internal-elb,Value=1
    echo "  ✓ Tagged private subnet: $s"
  done
  echo "  ✓ Tagged public subnet: $PUBLIC_SUBNET_ID"
}
#
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Create a Single AZ VPC (using rosa create network)
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
#
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Check for existing VPCs: if any, offer to reuse one instead of creating a new one.
# Returns 0 and sets VPC_ID_VALUE, PRIV_SUB_2a, PUBLIC_SUB_2a if the user picks an existing VPC, 1 otherwise.
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
Pick_Existing_VPC() {
local VPC_LIST VPC_N CHOICE PICKED PRIV PUB
AWS_REGION=$(aws configure get region 2>/dev/null || true)
AWS_REGION=${AWS_REGION:-${AWS_DEFAULT_REGION:-}}
[ -z "$AWS_REGION" ] && return 1
VPC_LIST=$(aws ec2 describe-vpcs --region "$AWS_REGION" --filters Name=isDefault,Values=false \
  --query 'Vpcs[].[VpcId,CidrBlock,Tags[?Key==`Name`]|[0].Value]' --output text 2>/dev/null | tr -d '\r' || true)
[ -z "$VPC_LIST" ] && return 1
echo "#"
echo "# WARNING: found existing VPC(s) in $AWS_REGION:"
VPC_N=0
while IFS=$'\t' read -r _id _cidr _name; do
  VPC_N=$((VPC_N+1))
  echo "#   $VPC_N) $_id  $_cidr  ${_name:--}"
done <<< "$VPC_LIST"
echo "# The new cluster can be installed in one of these VPCs instead of creating a new one."
while true; do
  read -r -p "# Select a VPC number to reuse, or press Enter to create a new VPC: " CHOICE </dev/tty || return 1
  [ -z "$CHOICE" ] && return 1
  if [[ "$CHOICE" =~ ^[0-9]+$ ]] && [ "$CHOICE" -ge 1 ] && [ "$CHOICE" -le "$VPC_N" ]; then break; fi
  echo "# Invalid choice"
done
PICKED=$(echo "$VPC_LIST" | sed -n "${CHOICE}p" | awk '{print $1}')
PRIV=$(aws ec2 describe-subnets --region "$AWS_REGION" --filters Name=vpc-id,Values="$PICKED" Name=tag:kubernetes.io/role/internal-elb,Values=1 --query 'Subnets[0].SubnetId' --output text 2>/dev/null || true)
PUB=$(aws ec2 describe-subnets --region "$AWS_REGION" --filters Name=vpc-id,Values="$PICKED" Name=tag:kubernetes.io/role/elb,Values=1 --query 'Subnets[0].SubnetId' --output text 2>/dev/null || true)
if [ -z "$PRIV" ] || [ "$PRIV" = "None" ] || [ -z "$PUB" ] || [ "$PUB" = "None" ]; then
  echo "# VPC $PICKED has no subnets tagged kubernetes.io/role/internal-elb and kubernetes.io/role/elb: cannot reuse it, a new VPC will be created."
  return 1
fi
VPC_ID_VALUE=$PICKED
New_Subnets_In_VPC "$PICKED" "$PRIV" "$PUB" || return 1
SUBNET_IDS=$PRIV_SUB_2a","$PUBLIC_SUB_2a
VPC_REUSED=yes
echo "Reusing existing VPC $VPC_ID_VALUE (Public: $PUBLIC_SUB_2a, Private: $PRIV_SUB_2a)" 2>&1 |tee -a "$CLUSTER_LOG"
return 0
}
#
# Only one ocm-role is allowed per AWS account/organization: reuse it if it already exists.
Ensure_OCM_Role() {
if rosa list ocm-role 2>/dev/null | grep -q "arn:aws:iam"; then
  echo "# OCM role already exists for this account/organization: reusing it" 2>&1 |tee -a "$CLUSTER_LOG"
  rosa list ocm-role >> "$CLUSTER_LOG" 2>&1 || true
  return 0
fi
rosa create ocm-role --no-console --prefix "$PREFIX" --mode auto -y </dev/null >> "$CLUSTER_LOG" 2>&1 || { echo "ERROR: 'rosa create ocm-role' failed, check $CLUSTER_LOG" 2>&1 |tee -a "$CLUSTER_LOG"; exit 1; }
}
#
Get_Account_Role_ARNs() {
# Uses IAM directly: 'rosa list account-roles' takes ~40s (downloads the whole OCM versions list)
local infix=${1:-}
INSTALL_ARN=$(aws iam get-role --role-name "${PREFIX}-${infix}Installer-Role" --query Role.Arn --output text) || { step_failed "aws iam get-role ${PREFIX}-${infix}Installer-Role"; return 1; }
WORKER_ARN=$(aws iam get-role --role-name "${PREFIX}-${infix}Worker-Role" --query Role.Arn --output text) || { step_failed "aws iam get-role ${PREFIX}-${infix}Worker-Role"; return 1; }
SUPPORT_ARN=$(aws iam get-role --role-name "${PREFIX}-${infix}Support-Role" --query Role.Arn --output text) || { step_failed "aws iam get-role ${PREFIX}-${infix}Support-Role"; return 1; }
}
#
SingleAZ_VPC() {
#set +x
echo "#"
touch $CLUSTER_LOG || return 1
# set to yes/no only once the VPC is known: the failed-install cleanup keeps any VPC it is not sure about
VPC_REUSED=""
aws sts get-caller-identity >> "$CLUSTER_LOG" 2>&1 || { step_failed "aws sts get-caller-identity"; return 1; }
aws iam get-role --role-name "AWSServiceRoleForElasticLoadBalancing" >> "$CLUSTER_LOG" 2>&1 || true
echo "#" 2>&1 |tee -a "$CLUSTER_LOG"
#
if Pick_Existing_VPC; then
  echo "VPC selection ... done! " 2>&1 |tee -a "$CLUSTER_LOG"
  return 0
fi
  echo "Creating network using 'rosa create network'..." >> "$CLUSTER_LOG" 2>&1
  VPC_ID_VALUE=""
  rosa create network --param Name=$CLUSTER_NAME --mode auto 2>&1 |tee -a "$CLUSTER_LOG" || { step_failed "rosa create network"; return 1; }

#
echo "... Waiting for NGW to warm up " 2>&1 |tee -a "$CLUSTER_LOG"
#sleep_120
#
  echo "Network creaated and saved to $CLUSTER_LOG"
# Extract subnet IDs for cluster creation 
#
PRIV_SUB_2a=$(grep "Resource: .*SubnetPrivate.*Type: AWS::EC2::Subnet" "$CLUSTER_LOG" | sed -E 's/.*ID:.*(subnet-[a-z0-9]+).*/\1/' |tr -d '\r' | paste -sd "," - || true)
PUBLIC_SUB_2a=$(grep "Resource: .*SubnetPublic.*Type: AWS::EC2::Subnet" "$CLUSTER_LOG" | sed -E 's/.*ID:.*(subnet-[a-z0-9]+).*/\1/'| tr -d '\r' | paste -sd "," - || true)
#
SUBNET_IDS=$PRIV_SUB_2a","$PUBLIC_SUB_2a
#
# Extract VPC_ID from subnet (needed by Create_Jump_Host)
if ! is_aws_id subnet "$PUBLIC_SUB_2a" || ! is_aws_id subnet "$PRIV_SUB_2a"; then
  step_failed "lettura delle subnet create (vedi $CLUSTER_LOG)"; return 1
fi
VPC_ID_VALUE=$(aws ec2 describe-subnets --subnet-ids "${PUBLIC_SUB_2a%%,*}" --query "Subnets[0].VpcId" --output text 2>/dev/null) || VPC_ID_VALUE=""
is_aws_id vpc "$VPC_ID_VALUE" || { step_failed "lettura della VPC creata (vedi $CLUSTER_LOG)"; return 1; }
VPC_REUSED=no
echo "VPC_ID_VALUE (from subnet): " $VPC_ID_VALUE
#
echo "Public Subnet: "  $PUBLIC_SUB_2a
echo "Private Subnet: " $PRIV_SUB_2a
#
echo "#" 2>&1 |tee -a "$CLUSTER_LOG"
echo "VPC creation ... done! " 2>&1 |tee -a "$CLUSTER_LOG"
echo "#" 2>&1 |tee -a "$CLUSTER_LOG"
}
#
#
#
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Shared VPC helpers: a VPC (and its IGW/NGW/route tables) may host more than one HCP cluster
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# A step failed: say so and return 1. Creation functions check every step explicitly, because errexit
# is off whenever a caller uses "function || ..." or "function && ...".
step_failed() {
  option_picked "ERRORE: '$1' fallito: fase interrotta, nessun passo successivo eseguito. Le risorse gia' create restano in AWS." >&2
  return 1
}

# $1 = id prefix (vpc, subnet, sg, i, ...), $2 = value returned by AWS
is_aws_id() { [[ "${2:-}" == "$1"-* && "${2:-}" != *[[:space:]]* ]]; }

# 0 = cluster registered in ROSA, 1 = not registered, 2 = cannot be verified
Rosa_Cluster_Registered() {
  local list
  list=$(rosa list clusters 2>/dev/null) || return 2
  awk -v n="$1" '$2 == n { f = 1 } END { exit !f }' <<< "$list" && return 0
  return 1
}

# Uninstalls cluster $1 (log $2). 0 = uninstall confirmed; 1 = delete refused; 2 = uninstall not confirmed.
# Roles, OIDC and network must be left alone unless this returns 0.
Rosa_Uninstall_Cluster() {
  local name=$1 log=$2 state registered=0
  state=$(rosa describe cluster -c "$name" -o json 2>/dev/null | jq -r '.state // empty' 2>/dev/null || true)
  if [[ "$state" != "uninstalling" ]]; then
    rosa delete cluster -c "$name" --yes >> "$log" 2>&1 || return 1
  fi
  if ! rosa logs uninstall -c "$name" --watch >> "$log" 2>&1; then
    Rosa_Cluster_Registered "$name" || registered=$?
    [[ "$registered" -eq 1 ]] || return 2
  fi
  return 0
}

# Rule for every check below: if it cannot be verified, the VPC is considered in use (nothing is deleted).
# Returns 0 if another ROSA cluster (any topology, uninstalling included), different from $1, has subnets
# in VPC $2, or if this cannot be verified. Returns 1 if no other ROSA cluster uses it.
Other_Clusters_In_VPC() {
local self=$1 vpc=$2 list json names c subs s vpc_subs
local region="${AWS_REGION:-$(aws configure get region 2>/dev/null || true)}"
[[ "$vpc" == vpc-* && "$vpc" != *[[:space:]]* ]] || return 0
vpc_subs=$(aws ec2 describe-subnets ${region:+--region "$region"} --filters "Name=vpc-id,Values=$vpc" --query 'Subnets[].SubnetId' --output text 2>/dev/null) || return 0
vpc_subs=" $(printf '%s' "$vpc_subs" | tr '\t\n' '  ') "
list=$(rosa list clusters 2>/dev/null) || return 0
# every data row: an unexpected line gives a name that "describe" rejects, so the VPC is kept
names=$(printf '%s\n' "$list" | awk 'NF && $1 != "ID" && $1 !~ /^(WARN|INFO|W:|I:)/ && tolower($0) !~ /no clusters/ {print $2}')
for c in $names; do
  [[ "$c" == "$self" ]] && continue
  json=$(rosa describe cluster -c "$c" -o json 2>/dev/null) || return 0
  [[ -n "$json" ]] || return 0
  subs=$(printf '%s' "$json" | jq -r '.aws.subnet_ids[]?' 2>/dev/null) || return 0
  for s in $subs; do
    [[ "$vpc_subs" == *" $s "* ]] && return 0
  done
done
return 1
}
#
# 0 = live EC2 instances match the filter (or they cannot be listed); 1 = none. $1=vpc-id|subnet-id $2=value
Ec2_Has_Live_Instances() {
  local ids region="${AWS_REGION:-$(aws configure get region 2>/dev/null || true)}"
  ids=$(aws ec2 describe-instances ${region:+--region "$region"} --filters "Name=$1,Values=$2" \
    "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null) || return 0
  [[ -n "${ids//[[:space:]]/}" && "$ids" != "None" ]]
}
#
# Call it AFTER cluster $1 has been uninstalled: its workers are gone, so any instance left in VPC $2
# belongs to someone else (SNO, lab bastion, Classic, ...). 0 = VPC in use; 1 = it can be deleted.
Vpc_Is_In_Use() {
  local self=$1 vpc=$2 i
  Other_Clusters_In_VPC "$self" "$vpc" && return 0
  for i in 1 2 3 4 5 6 7 8; do
    Ec2_Has_Live_Instances vpc-id "$vpc" || return 1
    sleep 15
  done
  return 0
}
#
# Security groups created by the script for a private cluster, when its VPC is kept. $1=cluster $2=VPC
Delete_Cluster_Security_Groups() {
  local cluster=$1 vpc=$2 name sg try
  local region="${AWS_REGION:-$(aws configure get region 2>/dev/null || true)}"
  for name in "${cluster}-SG" "${cluster}-api-sg"; do
    sg=$(aws ec2 describe-security-groups ${region:+--region "$region"} \
      --filters "Name=vpc-id,Values=$vpc" "Name=group-name,Values=$name" \
      --query 'SecurityGroups[].GroupId' --output text 2>/dev/null) || { echo "WARNING: cannot look up security group $name"; continue; }
    [[ -n "$sg" && "$sg" != "None" ]] || continue
    for try in 1 2 3 4 5 6 7 8 9 10 11 12; do
      if aws ec2 delete-security-group ${region:+--region "$region"} --group-id "$sg" >/dev/null 2>&1; then
        echo "Deleted security group $name ($sg)"
        break
      fi
      if [[ "$try" -lt 12 ]]; then sleep 10; else echo "WARNING: security group $name ($sg) is still present"; fi
    done
  done
  return 0
}
#
Vpc_Delete_Load_Balancers_In_Vpc() {
  local vpc="$1" region="${2:-$AWS_REGION}" lb L clb n=0
  [[ -n "$vpc" ]] || return 0
  if [[ -n "${VPC_LB_PURGED[$vpc]:-}" ]]; then
    return 0
  fi
  for lb in $(aws elbv2 describe-load-balancers --region "$region" \
    --query "LoadBalancers[?VpcId=='$vpc'].LoadBalancerArn" --output text 2>/dev/null || true); do
    [[ -z "$lb" ]] && continue
    for L in $(aws elbv2 describe-listeners --load-balancer-arn "$lb" --region "$region" \
      --query 'Listeners[].ListenerArn' --output text 2>/dev/null || true); do
      aws elbv2 delete-listener --listener-arn "$L" --region "$region" 2>/dev/null || true
    done
    aws elbv2 delete-load-balancer --load-balancer-arn "$lb" --region "$region" 2>/dev/null || true
    echo "    Deleted ALB/NLB: $lb"
    n=$((n + 1))
  done
  for clb in $(aws elb describe-load-balancers --region "$region" \
    --query "LoadBalancerDescriptions[?VPCId=='$vpc'].LoadBalancerName" --output text 2>/dev/null || true); do
    [[ -z "$clb" ]] && continue
    aws elb delete-load-balancer --load-balancer-name "$clb" --region "$region" 2>/dev/null || true
    echo "    Deleted Classic LB: $clb"
    n=$((n + 1))
  done
  if [[ "$n" -gt 0 ]]; then
    echo "  → Removed $n load balancer(s) in VPC $vpc"
    sleep 25
  fi
  VPC_LB_PURGED[$vpc]=1
}

Vpc_Extra_Subnet_Count() {
  local vpc="$1" region="${2:-$AWS_REGION}" sn cf count=0
  for sn in $(aws ec2 describe-subnets --region "$region" --filters Name=vpc-id,Values="$vpc" \
    --query 'Subnets[].SubnetId' --output text 2>/dev/null); do
    cf=$(aws ec2 describe-subnets --region "$region" --subnet-ids "$sn" \
      --query 'Subnets[0].Tags[?Key==`aws:cloudformation:stack-name`].Value|[0]' --output text 2>/dev/null || true)
    [[ -z "$cf" || "$cf" == "None" ]] && count=$((count + 1))
  done
  echo "$count"
}

Vpc_Delete_Custom_Security_Groups_In_Vpc() {
  local vpc="$1" region="${2:-$AWS_REGION}" sg n=0 pass=0
  local -a sgs=()
  while read -r sg; do
    [[ -n "$sg" && "$sg" != "None" ]] && sgs+=("$sg")
  done < <(aws ec2 describe-security-groups --region "$region" --filters "Name=vpc-id,Values=$vpc" \
    --query 'SecurityGroups[?GroupName!=`default`].GroupId' --output text 2>/dev/null | tr '\t' '\n')
  [[ ${#sgs[@]} -eq 0 ]] && return 0
  echo "  → Security group custom in $vpc (la console li cancella con la VPC; CloudFormation no):"
  for sg in "${sgs[@]}"; do
    local _in _out
    _in=$(aws ec2 describe-security-groups --group-ids "$sg" --region "$region" \
      --query 'SecurityGroups[0].IpPermissions' --output json 2>/dev/null || echo '[]')
    _out=$(aws ec2 describe-security-groups --group-ids "$sg" --region "$region" \
      --query 'SecurityGroups[0].IpPermissionsEgress' --output json 2>/dev/null || echo '[]')
    [[ "$_in" != "[]" && "$_in" != "null" ]] && \
      aws ec2 revoke-security-group-ingress --group-id "$sg" --region "$region" --ip-permissions "$_in" >/dev/null 2>&1 || true
    [[ "$_out" != "[]" && "$_out" != "null" ]] && \
      aws ec2 revoke-security-group-egress --group-id "$sg" --region "$region" --ip-permissions "$_out" >/dev/null 2>&1 || true
  done
  while [[ "$pass" -lt 5 ]]; do
    pass=$((pass + 1))
    sgs=()
    while read -r sg; do
      [[ -n "$sg" && "$sg" != "None" ]] && sgs+=("$sg")
    done < <(aws ec2 describe-security-groups --region "$region" --filters "Name=vpc-id,Values=$vpc" \
      --query 'SecurityGroups[?GroupName!=`default`].GroupId' --output text 2>/dev/null | tr '\t' '\n')
    [[ ${#sgs[@]} -eq 0 ]] && break
    for sg in "${sgs[@]}"; do
      if aws ec2 delete-security-group --group-id "$sg" --region "$region" >/dev/null 2>&1; then
        echo "    ✓ $sg"
        n=$((n + 1))
      fi
    done
  done
  sgs=()
  while read -r sg; do
    [[ -n "$sg" && "$sg" != "None" ]] && sgs+=("$sg")
  done < <(aws ec2 describe-security-groups --region "$region" --filters "Name=vpc-id,Values=$vpc" \
    --query 'SecurityGroups[?GroupName!=`default`].GroupId' --output text 2>/dev/null | tr '\t' '\n')
  [[ ${#sgs[@]} -gt 0 ]] && echo "  ⚠ SG ancora presenti: ${sgs[*]}"
  [[ "$n" -gt 0 ]] && echo "  → Rimossi $n security group"
  return 0
}

Vpc_Start_Nat_Gateway_Delete() {
  local vpc="$1" region="${2:-$AWS_REGION}" ngw n=0 a allocs
  [[ -n "$vpc" ]] || return 0
  # Remember the EIPs now: once the NAT is deleted they cannot be linked to this VPC any more
  allocs=$(aws ec2 describe-nat-gateways --region "$region" \
    --filter "Name=vpc-id,Values=$vpc" \
    --query 'NatGateways[?State!=`deleted`].NatGatewayAddresses[].AllocationId' --output text 2>/dev/null || true)
  for a in $allocs; do
    [[ "$a" == eipalloc-* ]] || continue
    [[ " ${VPC_NAT_EIPS[$vpc]:-} " == *" $a "* ]] || VPC_NAT_EIPS[$vpc]="${VPC_NAT_EIPS[$vpc]:-} $a"
  done
  for ngw in $(aws ec2 describe-nat-gateways --region "$region" \
    --filter "Name=vpc-id,Values=$vpc" \
    --query 'NatGateways[?State!=`deleted` && State!=`failed`].NatGatewayId' --output text 2>/dev/null || true); do
    [[ -z "$ngw" ]] && continue
    echo "  → NAT Gateway $ngw (delete avviato subito)"
    aws ec2 delete-nat-gateway --nat-gateway-id "$ngw" --region "$region" >/dev/null 2>&1 || true
    n=$((n + 1))
  done
  [[ "$n" -gt 0 ]] && echo "  → $n NAT in cancellazione (AWS ~2–5 min, proseguiamo in parallelo)"
  return 0
}

# Releases the EIPs of the deleted NAT gateways. EIPs owned by a CloudFormation stack are left to the stack.
# Always returns 0: what could not be released stays in VPC_NAT_EIPS[vpc].
Vpc_Release_Nat_Eips() {
  local vpc="$1" region="${2:-$AWS_REGION}" a out left=""
  [[ -n "$vpc" ]] || return 0
  for a in ${VPC_NAT_EIPS[$vpc]:-}; do
    if ! out=$(aws ec2 describe-addresses --allocation-ids "$a" --region "$region" \
        --query 'Addresses[0].Tags[?Key==`aws:cloudformation:stack-name`].Value|[0]' --output text 2>&1); then
      [[ "$out" == *NotFound* ]] || left="$left $a"
      continue
    fi
    [[ -n "$out" && "$out" != "None" ]] && continue
    if aws ec2 release-address --allocation-id "$a" --region "$region" >/dev/null 2>&1; then
      echo "    EIP del NAT rilasciato: $a"
    else
      echo "  ⚠ EIP $a non rilasciato"
      left="$left $a"
    fi
  done
  VPC_NAT_EIPS[$vpc]="$left"
  return 0
}

# Every non-main route table, including those with no association left (they block delete-vpc)
Vpc_Delete_Non_Main_Route_Tables() {
  local vpc="$1" region="${2:-$AWS_REGION}" rtb
  [[ -n "$vpc" ]] || return 0
  for rtb in $(aws ec2 describe-route-tables --region "$region" --filters Name=vpc-id,Values="$vpc" --output json 2>/dev/null \
      | jq -r '.RouteTables[]? | select(([.Associations[]? | select(.Main == true)] | length) == 0) | .RouteTableId' 2>/dev/null || true); do
    aws ec2 delete-route-table --route-table-id "$rtb" --region "$region" >/dev/null 2>&1 || echo "  ⚠ route table $rtb non eliminata"
  done
  return 0
}

# 0 = the VPC exists; 1 = it is gone; 2 = cannot be verified
Vpc_State() {
  local out
  if out=$(aws ec2 describe-vpcs --vpc-ids "$1" --region "$2" --query 'Vpcs[0].VpcId' --output text 2>&1); then
    [[ -z "$out" || "$out" == "None" ]] && return 1
    return 0
  fi
  [[ "$out" == *InvalidVpcID.NotFound* ]] && return 1
  return 2
}

# Prints the stack status: DELETE_COMPLETE only when AWS says it does not exist, UNKNOWN on any other error
Cf_Stack_Status() {
  local out
  if out=$(aws cloudformation describe-stacks --stack-name "$1" --region "$2" \
      --query 'Stacks[0].StackStatus' --output text 2>&1); then
    echo "${out:-UNKNOWN}"
  elif [[ "$out" == *"does not exist"* ]]; then
    echo DELETE_COMPLETE
  else
    echo UNKNOWN
  fi
}

Vpc_Wait_Nat_Gateways_Gone() {
  local vpc="$1" region="${2:-$AWS_REGION}" rem i=0
  while [[ $i -lt 20 ]]; do
    rem=$(aws ec2 describe-nat-gateways --region "$region" \
      --filter "Name=vpc-id,Values=$vpc" \
      --query 'NatGateways[?State!=`deleted` && State!=`failed`]|length(@)' --output text 2>/dev/null || echo "?")
    rem=${rem//None/0}
    [[ -z "$rem" || "$rem" == "0" ]] && { echo "  ✓ NAT eliminato (~$((i * 15))s)"; return 0; }
    echo "  … NAT in cancellazione ($rem attivi, ~$((i * 15))s)"
    sleep 15
    i=$((i + 1))
  done
  echo "  ⚠ NAT ancora presente — CloudFormation proseguirà"
}

Vpc_Delete_Nat_Gateways_And_Wait() {
  local vpc="$1" region="${2:-$AWS_REGION}"
  Vpc_Start_Nat_Gateway_Delete "$vpc" "$region"
  Vpc_Wait_Nat_Gateways_Gone "$vpc" "$region"
  Vpc_Release_Nat_Eips "$vpc" "$region"
}

Vpc_Release_Elastic_Ips_In_Vpc() {
  local vpc="$1" region="${2:-$AWS_REGION}" alloc assoc eni vpc_eni n=0
  for alloc in $(aws ec2 describe-addresses --region "$region" --filters Name=domain,Values=vpc \
    --query 'Addresses[].AllocationId' --output text 2>/dev/null || true); do
    [[ -z "$alloc" || "$alloc" == "None" ]] && continue
    assoc=$(aws ec2 describe-addresses --allocation-ids "$alloc" --region "$region" \
      --query 'Addresses[0].AssociationId' --output text 2>/dev/null || true)
    eni=$(aws ec2 describe-addresses --allocation-ids "$alloc" --region "$region" \
      --query 'Addresses[0].NetworkInterfaceId' --output text 2>/dev/null || true)
    vpc_eni=
    if [[ -n "$eni" && "$eni" != "None" ]]; then
      vpc_eni=$(aws ec2 describe-network-interfaces --network-interface-ids "$eni" --region "$region" \
        --query 'NetworkInterfaces[0].VpcId' --output text 2>/dev/null || true)
    fi
    if [[ "$vpc_eni" == "$vpc" ]]; then
      [[ -n "$assoc" && "$assoc" != "None" ]] && aws ec2 disassociate-address --association-id "$assoc" --region "$region" 2>/dev/null || true
      if aws ec2 release-address --allocation-id "$alloc" --region "$region" 2>/dev/null; then
        echo "    EIP rilasciato: $alloc"
        n=$((n + 1))
      fi
    fi
  done
  [[ "$n" -gt 0 ]] && echo "  → $n EIP rilasciati in $vpc"
  return 0
}

Vpc_Detach_Internet_Gateway_In_Vpc() {
  local vpc="$1" region="${2:-$AWS_REGION}" rtb IG
  for rtb in $(aws ec2 describe-route-tables --region "$region" --filters Name=vpc-id,Values="$vpc" \
    --query 'RouteTables[].RouteTableId' --output text 2>/dev/null); do
    [[ -z "$rtb" ]] && continue
    aws ec2 delete-route --route-table-id "$rtb" --destination-cidr-block 0.0.0.0/0 --region "$region" 2>/dev/null || true
  done
  for IG in $(aws ec2 describe-internet-gateways --region "$region" \
    --filters Name=attachment.vpc-id,Values="$vpc" \
    --query 'InternetGateways[].InternetGatewayId' --output text 2>/dev/null); do
    [[ -z "$IG" || "$IG" == "None" ]] && continue
    echo "  → Internet Gateway $IG detach/delete"
    aws ec2 detach-internet-gateway --internet-gateway-id "$IG" --vpc-id "$vpc" --region "$region" 2>/dev/null || true
    aws ec2 delete-internet-gateway --internet-gateway-id "$IG" --region "$region" 2>/dev/null || true
  done
}

Vpc_Eager_Drain_Egress_In_Vpc() {
  local vpc="$1" region="${2:-$AWS_REGION}"
  [[ -n "$vpc" && "$vpc" != "None" ]] || return 0
  if [[ -n "${VPC_EGRESS_EAGER[$vpc]:-}" ]]; then
    return 0
  fi
  VPC_EGRESS_EAGER[$vpc]=1
  echo "  ⚡ NAT/IGW/EIP immediati in $vpc"
  Vpc_Start_Nat_Gateway_Delete "$vpc" "$region"
  Vpc_Release_Elastic_Ips_In_Vpc "$vpc" "$region"
  Vpc_Detach_Internet_Gateway_In_Vpc "$vpc" "$region"
  return 0
}

Vpc_Finish_Empty_Vpc() {
  local VPC_ID="$1" region="${2:-$AWS_REGION}" sn IG
  aws ec2 describe-vpcs --vpc-ids "$VPC_ID" --region "$region" &>/dev/null || return 0
  echo "  → Finishing VPC $VPC_ID (subnet/IGW)…"
  Vpc_Delete_Load_Balancers_In_Vpc "$VPC_ID" "$region"
  Vpc_Delete_Custom_Security_Groups_In_Vpc "$VPC_ID" "$region"
  Vpc_Delete_Endpoints_In_Vpc "$VPC_ID" "$region"
  for sn in $(aws ec2 describe-subnets --region "$region" --filters Name=vpc-id,Values="$VPC_ID" \
    --query 'Subnets[].SubnetId' --output text 2>/dev/null); do
    Prepare_Subnet_For_Deletion "$sn" "$region"
    aws ec2 delete-subnet --subnet-id "$sn" --region "$region" 2>/dev/null || true
  done
  Vpc_Delete_Non_Main_Route_Tables "$VPC_ID" "$region"
  IG=$(aws ec2 describe-internet-gateways --region "$region" \
    --filters Name=attachment.vpc-id,Values="$VPC_ID" \
    --query 'InternetGateways[0].InternetGatewayId' --output text 2>/dev/null || true)
  [[ -n "$IG" && "$IG" != "None" ]] && aws ec2 detach-internet-gateway --internet-gateway-id "$IG" --vpc-id "$VPC_ID" --region "$region" 2>/dev/null || true
  [[ -n "$IG" && "$IG" != "None" ]] && aws ec2 delete-internet-gateway --internet-gateway-id "$IG" --region "$region" 2>/dev/null || true
  aws ec2 delete-vpc --vpc-id "$VPC_ID" --region "$region" >/dev/null 2>&1 && echo "  ✓ VPC $VPC_ID eliminata" && return 0
  echo "  ⚠ VPC $VPC_ID non eliminata (dipendenze rimaste). Lo script prosegue."
  return 0
}

Wait_Cf_Stack_Delete() {
  local stack="$1" region="${2:-$AWS_REGION}" vpc="${3:-}" i=0 status _tried_finish=no
  echo "  CloudFormation '$stack' (NAT già drenato — atteso ~1–5 min, non 15–20)…"
  while [[ $i -lt 42 ]]; do
    status=$(Cf_Stack_Status "$stack" "$region")
    if [[ "$status" == "DELETE_COMPLETE" ]]; then
      echo "  ✓ Stack '$stack' eliminato"
      return 0
    fi
    if [[ -n "$vpc" ]] && [[ "$_tried_finish" != "yes" ]] && [[ $i -ge 12 ]]; then
      _tried_finish=yes
      Vpc_Finish_Empty_Vpc "$vpc" "$region" || true
    fi
    if ! aws ec2 describe-vpcs --vpc-ids "$vpc" --region "$region" &>/dev/null 2>&1; then
      [[ -n "$vpc" ]] && echo "  ✓ VPC $vpc già assente — attendo solo chiusura stack"
    fi
    echo "  … CF: $status (~$((i * 10))s)"
    sleep 10
    i=$((i + 1))
  done
  [[ -n "$vpc" ]] && Vpc_Finish_Empty_Vpc "$vpc" "$region" || true
  status=$(Cf_Stack_Status "$stack" "$region")
  if [[ "$status" == "DELETE_COMPLETE" ]]; then
    echo "  ✓ Stack '$stack' eliminato"
    return 0
  fi
  option_picked "Stack '$stack' NON eliminato (stato: $status)"
  return 1
}

Vpc_Terminate_All_Instances_In_Vpc() {
  local vpc="$1" region="${2:-$AWS_REGION}" iids
  iids=$(aws ec2 describe-instances --region "$region" \
    --filters "Name=vpc-id,Values=$vpc" \
              "Name=instance-state-name,Values=running,pending,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null || true)
  if [[ -n "$iids" ]]; then
    echo "  → Terminating all instances in VPC: $iids"
    aws ec2 terminate-instances --instance-ids $iids --region "$region" >/dev/null 2>&1 || true
    sleep 45
  fi
}

Vpc_Delete_Endpoints_In_Vpc() {
  local vpc="$1" region="${2:-$AWS_REGION}" e
  for e in $(aws ec2 describe-vpc-endpoints --region "$region" \
    --filters "Name=vpc-id,Values=$vpc" \
    --query 'VpcEndpoints[].VpcEndpointId' --output text 2>/dev/null || true); do
    aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$e" --region "$region" 2>/dev/null || true
  done
}

Diagnose_Subnet_Blockers() {
  local sn="$1" region="${2:-$AWS_REGION}"
  echo "  Blockers still in subnet $sn:"
  aws ec2 describe-network-interfaces --region "$region" \
    --filters "Name=subnet-id,Values=$sn" \
    --query 'NetworkInterfaces[].[NetworkInterfaceId,Status,Description,InterfaceType,Attachment.InstanceId]' \
    --output table 2>/dev/null || true
  aws ec2 describe-instances --region "$region" --filters "Name=subnet-id,Values=$sn" \
    --query 'Reservations[].Instances[].[InstanceId,State.Name,Tags[?Key==`Name`].Value|[0]]' \
    --output table 2>/dev/null || true
}

# Remove ENIs/NAT/instances blocking subnet delete (SNO/lab subnets outside ROSA CF stack).
Prepare_Subnet_For_Deletion() {
  local sn="$1" region="${2:-$AWS_REGION}" iid n a eni attach i
  [[ -n "$sn" && "$sn" != "None" ]] || return 0
  echo "  → Draining dependencies in subnet $sn"
  local iids
  iids=$(aws ec2 describe-instances --region "$region" \
    --filters "Name=subnet-id,Values=$sn" \
              "Name=instance-state-name,Values=running,pending,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null || true)
  if [[ -n "$iids" ]]; then
    echo "    Terminating instance(s): $iids"
    aws ec2 terminate-instances --instance-ids $iids --region "$region" >/dev/null 2>&1 || true
    for i in 1 2 3 4 5 6 7 8 9 10; do
      sleep 15
      local left
      left=$(aws ec2 describe-instances --region "$region" --instance-ids $iids \
        --query 'Reservations[].Instances[?State.Name!=`terminated`].InstanceId' --output text 2>/dev/null || true)
      [[ -z "$left" ]] && break
    done
  fi
  local nats
  nats=$(aws ec2 describe-nat-gateways --region "$region" \
    --filter "Name=subnet-id,Values=$sn" "Name=state,Values=available,pending" \
    --query 'NatGateways[].NatGatewayId' --output text 2>/dev/null || true)
  for n in $nats; do
    echo "    Deleting NAT gateway $n"
    aws ec2 delete-nat-gateway --nat-gateway-id "$n" --region "$region" 2>/dev/null || true
  done
  [[ -n "$nats" ]] && sleep 30
  local assocs
  assocs=$(aws ec2 describe-route-tables --region "$region" \
    --filters "Name=association.subnet-id,Values=$sn" \
    --query 'RouteTables[].Associations[?SubnetId==`'"$sn"'`].RouteTableAssociationId' --output text 2>/dev/null || true)
  for a in $assocs; do
    [[ -n "$a" && "$a" != "None" ]] && aws ec2 disassociate-route-table --association-id "$a" --region "$region" 2>/dev/null || true
  done
  local enis
  enis=$(aws ec2 describe-network-interfaces --region "$region" \
    --filters "Name=subnet-id,Values=$sn" \
    --query 'NetworkInterfaces[].NetworkInterfaceId' --output text 2>/dev/null || true)
  for eni in $enis; do
    attach=$(aws ec2 describe-network-interfaces --network-interface-ids "$eni" --region "$region" \
      --query 'NetworkInterfaces[0].Attachment.AttachmentId' --output text 2>/dev/null || true)
    [[ -n "$attach" && "$attach" != "None" ]] && \
      aws ec2 detach-network-interface --attachment-id "$attach" --force --region "$region" 2>/dev/null || true
    aws ec2 delete-network-interface --network-interface-id "$eni" --region "$region" 2>/dev/null || true
  done
  sleep 5
  enis=$(aws ec2 describe-network-interfaces --region "$region" \
    --filters "Name=subnet-id,Values=$sn" \
    --query 'NetworkInterfaces[?Status==`available`].NetworkInterfaceId' --output text 2>/dev/null || true)
  for eni in $enis; do
    aws ec2 delete-network-interface --network-interface-id "$eni" --region "$region" 2>/dev/null || true
  done
}

Vpc_Delete_Non_Cf_Subnets() {
  local vpc="$1" region="${2:-$AWS_REGION}" sn cf extra
  extra=$(Vpc_Extra_Subnet_Count "$vpc" "$region")
  if [[ "${extra:-0}" -eq 0 ]]; then
    echo "  No extra subnets outside ROSA stack in $vpc"
    return 0
  fi
  Vpc_Delete_Load_Balancers_In_Vpc "$vpc" "$region"
  Vpc_Terminate_All_Instances_In_Vpc "$vpc" "$region"
  Vpc_Delete_Endpoints_In_Vpc "$vpc" "$region"
  for sn in $(aws ec2 describe-subnets --region "$region" --filters Name=vpc-id,Values="$vpc" \
    --query 'Subnets[].SubnetId' --output text 2>/dev/null); do
    cf=$(aws ec2 describe-subnets --region "$region" --subnet-ids "$sn" \
      --query 'Subnets[0].Tags[?Key==`aws:cloudformation:stack-name`].Value|[0]' --output text 2>/dev/null || true)
    if [[ -z "$cf" || "$cf" == "None" ]]; then
      echo "Removing extra subnet $sn (not in ROSA stack)"
      Prepare_Subnet_For_Deletion "$sn" "$region"
      for i in 1 2 3 4 5 6; do
        if aws ec2 delete-subnet --region "$region" --subnet-id "$sn" 2>/dev/null; then
          echo "  ✓ Deleted subnet $sn"
          break
        fi
        echo "  Subnet $sn still blocked — draining again (attempt $i/6)"
        Prepare_Subnet_For_Deletion "$sn" "$region"
        sleep 20
      done
      if aws ec2 describe-subnets --subnet-ids "$sn" --region "$region" &>/dev/null; then
        echo "  ✗ Subnet $sn could not be deleted"
        Diagnose_Subnet_Blockers "$sn" "$region"
      fi
    fi
  done
}

Vpc_Warn_Before_Delete() {
  local vpc="$1" region="${2:-$AWS_REGION}"
  echo ""
  echo "Pre-delete check for VPC $vpc:"
  if [[ -f "${SNO_DIR:-.}/hub-n-sno-lab.env" ]]; then
    # shellcheck disable=SC1091
    source "${SNO_DIR}/hub-n-sno-lab.env" 2>/dev/null || true
    if [[ "${LAB_VPC_ID:-}" == "$vpc" ]]; then
      option_picked "This VPC is an active hub-n-sno lab — use Tools→9 for ordered cleanup first"
    fi
  fi
  command -v rosa &>/dev/null && rosa list clusters 2>/dev/null | head -5 || true
  aws ec2 describe-instances --region "$region" --filters "Name=vpc-id,Values=$vpc" \
    "Name=instance-state-name,Values=running,pending,stopping,stopped" \
    --query 'Reservations[].Instances[].[Tags[?Key==`Name`].Value|[0],InstanceId,SubnetId]' --output table 2>/dev/null || true
  echo ""
}

Count_Sno_Lab_Instances() {
  local region="${AWS_REGION:-$(aws configure get region 2>/dev/null)}"
  local n=0 iids
  for pattern in "*master-0" "*bootstrap*" "${LAB_BASTION_NAME}" "bastion-host-sno" "*-bastion"; do
    iids=$(aws ec2 describe-instances --region "$region" \
      --filters "Name=tag:Name,Values=$pattern" \
                "Name=instance-state-name,Values=running,pending,stopping,stopped" \
      --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null || true)
    for _ in $iids; do n=$((n + 1)); done
  done
  echo "$n"
}

# Returns 0 only when the VPC, its stack and the NAT EIPs are verified as deleted
Delete_Vpc_Full() {
  local VPC_ID="$1" region="${AWS_REGION:-$(aws configure get region 2>/dev/null)}" STACK_NAME="" stack MATCH
  local _stacks _vrc=0 _st _eips
  if [[ "$VPC_ID" != vpc-* ]]; then
    option_picked "Delete VPC: id VPC mancante o non valido ('${VPC_ID}'), nulla cancellato"
    return 1
  fi
  CLUSTER_LOG="${CLUSTER_LOG:-$INSTALL_DIR/delete-vpc.log}"
  if ! _stacks=$(aws cloudformation list-stacks --region "$region" \
      --query "StackSummaries[?StackStatus!='DELETE_COMPLETE'].StackName" --output text 2>/dev/null); then
    option_picked "Impossibile elencare gli stack CloudFormation: VPC $VPC_ID non toccata"
    return 1
  fi
  # a new attempt must drain again
  unset "VPC_LB_PURGED[$VPC_ID]" "VPC_EGRESS_EAGER[$VPC_ID]"
  Vpc_Eager_Drain_Egress_In_Vpc "$VPC_ID" "$region"
  for stack in $_stacks; do
    [[ "$stack" == "None" ]] && continue
    MATCH=$(aws cloudformation list-stack-resources --stack-name "$stack" --region "$region" \
      --query "StackResourceSummaries[?PhysicalResourceId=='$VPC_ID'].PhysicalResourceId" --output text 2>/dev/null || true)
    if [[ "$MATCH" == "$VPC_ID" ]]; then
      STACK_NAME="$stack"
      break
    fi
  done
  if [[ -n "$STACK_NAME" ]]; then
    echo "VPC $VPC_ID → CloudFormation stack $STACK_NAME"
    echo "  Teardown rapido: LB/SG/istanze → NAT (wait) → delete-stack (target ~3–5 min, non solo passivo 20 min)"
    Vpc_Terminate_All_Instances_In_Vpc "$VPC_ID" "$region"
    Vpc_Delete_Load_Balancers_In_Vpc "$VPC_ID" "$region"
    Vpc_Delete_Endpoints_In_Vpc "$VPC_ID" "$region"
    Vpc_Delete_Custom_Security_Groups_In_Vpc "$VPC_ID" "$region"
    if [[ "$(Vpc_Extra_Subnet_Count "$VPC_ID" "$region")" -gt 0 ]]; then
      Vpc_Delete_Non_Cf_Subnets "$VPC_ID" "$region"
    fi
    Vpc_Delete_Nat_Gateways_And_Wait "$VPC_ID" "$region"
    aws cloudformation delete-stack --stack-name "$STACK_NAME" --region "$region" || true
    Wait_Cf_Stack_Delete "$STACK_NAME" "$region" "$VPC_ID" || true
    Vpc_Finish_Empty_Vpc "$VPC_ID" "$region" || true
  else
    echo "VPC $VPC_ID → manual cleanup (no CloudFormation stack)"
    Vpc_Terminate_All_Instances_In_Vpc "$VPC_ID" "$region"
    Vpc_Delete_Load_Balancers_In_Vpc "$VPC_ID" "$region"
    Vpc_Delete_Endpoints_In_Vpc "$VPC_ID" "$region"
    Vpc_Delete_Custom_Security_Groups_In_Vpc "$VPC_ID" "$region"
    Vpc_Delete_Nat_Gateways_And_Wait "$VPC_ID" "$region"
    Vpc_Finish_Empty_Vpc "$VPC_ID" "$region" || true
  fi
  Vpc_Release_Nat_Eips "$VPC_ID" "$region"
  Vpc_State "$VPC_ID" "$region" || _vrc=$?
  if [[ "$_vrc" -ne 1 ]]; then
    option_picked "VPC $VPC_ID NON eliminata (o non verificabile)"
    return 1
  fi
  if [[ -n "$STACK_NAME" ]]; then
    _st=$(Cf_Stack_Status "$STACK_NAME" "$region")
    if [[ "$_st" != "DELETE_COMPLETE" ]]; then
      option_picked "VPC $VPC_ID eliminata, ma lo stack $STACK_NAME è in stato $_st"
      return 1
    fi
  fi
  _eips="${VPC_NAT_EIPS[$VPC_ID]:-}"
  if [[ -n "${_eips// /}" ]]; then
    option_picked "VPC $VPC_ID eliminata, ma restano Elastic IP da rilasciare:${_eips}"
    return 1
  fi
  return 0
}

# Deletes only the subnets of the cluster being removed. $1=VPC_ID $2=shared(yes/no) $3...=cluster subnets
# - VPC shared: all the cluster subnets are removed, except the one hosting a NAT GW still used by the other clusters
# - last cluster: only the subnets NOT managed by CloudFormation are removed (the stack deletes the others)
Delete_Cluster_Subnets() {
local vpc=$1 shared=$2 sn nat cf i; shift 2
for sn in "$@"; do
  cf=$(aws ec2 describe-subnets --subnet-ids "$sn" --query 'Subnets[0].Tags[?Key==`aws:cloudformation:stack-name`].Value|[0]' --output text 2>/dev/null || true)
  if [ "$shared" != "yes" ] && [ -n "$cf" ] && [ "$cf" != "None" ]; then continue; fi
  nat=$(aws ec2 describe-nat-gateways --filter Name=subnet-id,Values="$sn" Name=state,Values=pending,available --query 'NatGateways[0].NatGatewayId' --output text 2>/dev/null || true)
  if [ "$shared" == "yes" ] && [ -n "$nat" ] && [ "$nat" != "None" ]; then
    echo "WARNING: keeping subnet $sn, it hosts NAT GW $nat that is still used by other clusters in $vpc" 2>&1 |tee -a "$CLUSTER_LOG"
    continue
  fi
  # Shared VPC: never terminate what is still running in the subnet (e.g. a SNO installed next to the cluster)
  if [ "$shared" == "yes" ] && Ec2_Has_Live_Instances subnet-id "$sn"; then
    echo "WARNING: keeping subnet $sn, it still hosts instances (or they cannot be listed)" 2>&1 |tee -a "$CLUSTER_LOG"
    continue
  fi
  echo "Deleting subnet $sn" 2>&1 |tee -a "$CLUSTER_LOG"
  Prepare_Subnet_For_Deletion "$sn" "${AWS_REGION:-}"
  for i in 1 2 3 4 5 6; do
    aws ec2 delete-subnet --subnet-id "$sn" >> "$CLUSTER_LOG" 2>&1 && break
    Prepare_Subnet_For_Deletion "$sn" "${AWS_REGION:-}"
    sleep 20
  done
done
}
#
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Delete VPC 
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
#
Delete_VPC() {
  echo "Deleting VPC ${VPC_ID:-<unknown>} and its network (stack, NAT, EIPs)..." 2>&1 |tee -a "$CLUSTER_LOG"
  Delete_Vpc_Full "${VPC_ID:-}"
}
#
#
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Create a Single AZ VPC (the old way)
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
#
SingleAZ_VPC_OLD() {
#set +x
echo "#"
touch $CLUSTER_LOG
aws sts get-caller-identity >> "$CLUSTER_LOG" 2>&1
aws iam get-role --role-name "AWSServiceRoleForElasticLoadBalancing" >> "$CLUSTER_LOG" 2>&1 || true
echo "#" 2>&1 |tee -a "$CLUSTER_LOG"
#
VPC_ID_VALUE=$(aws ec2 create-vpc --cidr-block $VPC_CIDR_BLOCK --query Vpc.VpcId --output text)
echo "# Going to create the VPC: " $VPC_ID_VALUE 2>&1 |tee -a "$CLUSTER_LOG"
#
echo "VPC_ID_VALUE " $VPC_ID_VALUE >> "$CLUSTER_LOG" 2>&1
aws ec2 create-tags --resources $VPC_ID_VALUE --tags Key=Name,Value=$CLUSTER_NAME 2>&1 |tee -a "$CLUSTER_LOG"
aws ec2 modify-vpc-attribute --vpc-id $VPC_ID_VALUE --enable-dns-support
aws ec2 modify-vpc-attribute --vpc-id $VPC_ID_VALUE --enable-dns-hostnames
#
PUBLIC_SUB_2a=$(aws ec2 create-subnet --vpc-id $VPC_ID_VALUE --cidr-block $PubSUB_Single_AZ_CIDR_BLOCK --availability-zone ${AWS_REGION}a --query Subnet.SubnetId --output text)
echo "Creating the Public Subnet: " $PUBLIC_SUB_2a 2>&1 |tee -a "$CLUSTER_LOG"
#
# Automated service preflight checks verify that these resources are tagged correctly before you can use them
#
aws ec2 create-tags --resources $PUBLIC_SUB_2a --tags Key=kubernetes.io/role/elb,Value=1 2>&1 |tee -a "$CLUSTER_LOG"
#
PRIV_SUB_2a=$(aws ec2 create-subnet --vpc-id $VPC_ID_VALUE --cidr-block  $PrivSUB_Single_AZ_CIDR_BLOCK --availability-zone ${AWS_REGION}a --query Subnet.SubnetId --output text)
echo "Creating the Private Subnet: " $PRIV_SUB_2a 2>&1 |tee -a "$CLUSTER_LOG"
#
# Automated service preflight checks verify that these resources are tagged correctly before you can use them
#
aws ec2 create-tags --resources  $PRIV_SUB_2a --tags Key=kubernetes.io/role/internal-elb,Value=1 2>&1 |tee -a "$CLUSTER_LOG"
#
IGW=$(aws ec2 create-internet-gateway --query InternetGateway.InternetGatewayId --output text)
echo "Creating the IGW: " $IGW 2>&1 |tee -a "$CLUSTER_LOG"
aws ec2 attach-internet-gateway --vpc-id $VPC_ID_VALUE --internet-gateway-id $IGW >> "$CLUSTER_LOG" 2>&1
aws ec2 create-tags --resources $IGW --tags Key=Name,Value=$CLUSTER_NAME-IGW >> "$CLUSTER_LOG" 2>&1
#
PUBLIC_RT_ID=$(aws ec2 create-route-table --no-cli-pager --vpc-id $VPC_ID_VALUE --query RouteTable.RouteTableId --output text)
echo "Creating the Public Route Table: " $PUBLIC_RT_ID 2>&1 |tee -a "$CLUSTER_LOG"
aws ec2 create-route --route-table-id $PUBLIC_RT_ID --destination-cidr-block 0.0.0.0/0 --gateway-id $IGW >> "$CLUSTER_LOG" 2>&1
aws ec2 associate-route-table --subnet-id $PUBLIC_SUB_2a --route-table-id $PUBLIC_RT_ID >> "$CLUSTER_LOG" 2>&1
aws ec2 create-tags --resources $PUBLIC_RT_ID --tags Key=Name,Value=$CLUSTER_NAME-public-rtb >> "$CLUSTER_LOG" 2>&1
#
EIP_ADDRESS=$(aws ec2 allocate-address --domain vpc --query AllocationId --output text)
NAT_GATEWAY_ID=$(aws ec2 create-nat-gateway --subnet-id $PUBLIC_SUB_2a --allocation-id $EIP_ADDRESS --query NatGateway.NatGatewayId --output text)
echo "Creating the NGW: " $NAT_GATEWAY_ID 2>&1 |tee -a "$CLUSTER_LOG"
echo "... Waiting for NGW to warm up " 2>&1 |tee -a "$CLUSTER_LOG"
sleep_120
aws ec2 create-tags --resources $EIP_ADDRESS  --resources $NAT_GATEWAY_ID --tags Key=Name,Value=$CLUSTER_NAME-NAT-GW
#
PRIVATE_RT_ID1=$(aws ec2 create-route-table --no-cli-pager --vpc-id $VPC_ID_VALUE --query RouteTable.RouteTableId --output text)
echo "Creating the Private Route Table: " $PRIVATE_RT_ID1 2>&1 |tee -a "$CLUSTER_LOG"
aws ec2 create-route --route-table-id $PRIVATE_RT_ID1 --destination-cidr-block 0.0.0.0/0 --gateway-id $NAT_GATEWAY_ID >> "$CLUSTER_LOG" 2>&1
aws ec2 associate-route-table --subnet-id $PRIV_SUB_2a --route-table-id $PRIVATE_RT_ID1 >> "$CLUSTER_LOG" 2>&1
aws ec2 create-tags --resources $PRIVATE_RT_ID1 $EIP_ADDRESS --tags Key=Name,Value=$CLUSTER_NAME-private-rtb
#
aws ec2 create-vpc-endpoint --vpc-id $VPC_ID_VALUE --service-name com.amazonaws.${AWS_REGION}.s3 --route-table-id $PRIVATE_RT_ID1 >> "$CLUSTER_LOG" 2>&1
echo "Creating the VPC Endpoint: " $VPC_ID_VALUE  2>&1 |tee -a "$CLUSTER_LOG"
#
echo "#" 2>&1 |tee -a "$CLUSTER_LOG"
echo "VPC creation ... done! " 2>&1 |tee -a "$CLUSTER_LOG"
echo "#" 2>&1 |tee -a "$CLUSTER_LOG"
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Create a Multi-AZ VPC
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
#
MultiAZ_VPC() {
#set +x
echo "#" 
aws sts get-caller-identity >> "$CLUSTER_LOG" 2>&1
aws iam get-role --role-name "AWSServiceRoleForElasticLoadBalancing" >> "$CLUSTER_LOG" 2>&1 || true
echo "#" 2>&1 |tee -a "$CLUSTER_LOG"
echo "#" 2>&1 |tee -a "$CLUSTER_LOG"
#
VPC_REUSED=""
VPC_ID_VALUE=$(aws ec2 create-vpc --cidr-block $VPC_CIDR_BLOCK  --query Vpc.VpcId --output text)
VPC_REUSED=no
echo "Creating the VPC " $VPC_ID_VALUE 2>&1 |tee -a "$CLUSTER_LOG"
# 
echo "VPC_ID_VALUE " $VPC_ID_VALUE >> "$CLUSTER_LOG" 2>&1
aws ec2 create-tags --resources $VPC_ID_VALUE --tags Key=Name,Value=$CLUSTER_NAME >> "$CLUSTER_LOG" 2>&1
aws ec2 modify-vpc-attribute --vpc-id $VPC_ID_VALUE --enable-dns-support
aws ec2 modify-vpc-attribute --vpc-id $VPC_ID_VALUE --enable-dns-hostnames
# Find out how many az are available based on chosen region
_az_names=$(aws ec2 describe-availability-zones --region "$AWS_REGION" | jq -r '.AvailabilityZones[].ZoneName' | tr '\n' ' ' || true)
if [[ -z "${_az_names//[[:space:]]/}" ]]; then
  option_picked "Cannot list availability zones in ${AWS_REGION} (aws or jq failed). Returning to the menu."
  AZ_LIST_FAILED=1
  return 0
fi
# shellcheck disable=SC2206
AZ_ARRAY=($_az_names)
#
#set -x
# Asking user prompt to find how many az should be used for deployment, based on the maximum available within the region
# Dynamically and randomly choose the destination AZs based on how many of them the user wants to use
#AZ_COUNTER=${AZ_COUNTER:-${#AZ_ARRAY[@]}} Old option that gives the default
AZ_COUNTER=""
is_integer () {
        [[ "$1" =~ ^[[:digit:]]+$ ]] && [[ "$1" -ge 2 ]]
}

while ( ! is_integer "$AZ_COUNTER" );do
	read -r -p "The maximum number of AZ(s) in AWS Region $AWS_REGION is ${#AZ_ARRAY[@]}, on how many availability zones you want to deploy your ROSA cluster? (min: 2 max: ${#AZ_ARRAY[@]}) [default: ${#AZ_ARRAY[@]}]: " AZ_COUNTER
done

# control variable, if user inputs a number greater than the maximum number of az available, it will be reduced to this one.
[[ "$AZ_COUNTER" -gt ${#AZ_ARRAY[@]} ]] && AZ_COUNTER=${#AZ_ARRAY[@]}

option_picked "The number of availability zones used will be $AZ_COUNTER which is less or equal than the maximum available of ${#AZ_ARRAY[@]}"

DIFF=$(( ${#AZ_ARRAY[@]} - $AZ_COUNTER ))

LOOPCOUNT=$DIFF
while [ "$LOOPCOUNT" -gt 0 ]
do
        AZ_ARRAY=(${AZ_ARRAY[@]/${AZ_ARRAY[$RANDOM % ${#AZ_ARRAY[@]}]}})
        LOOPCOUNT=$(($LOOPCOUNT-1))
done

echo "${AZ_ARRAY[@]}"

#
AZ_PUB_ARRAY=()
AZ_PRIV_ARRAY=()
x=0
y=128
#echo "Listing all the availability zones inside the $AWS_REGION: ${AZ_ARRAY[*]}" >> "$CLUSTER_LOG" 2>&1
echo "Listing the availability zones that will be used from AWS region $AWS_REGION: ${AZ_ARRAY[*]}" 2>&1 |tee -a "$CLUSTER_LOG"

echo "Creating the Public and Private Subnets" 2>&1 |tee -a "$CLUSTER_LOG"
for az in "${AZ_ARRAY[@]}"
        do
        export AZP=$(echo $az| sed -e 's/\(.*\)/\U\1/g;s/-/_/g')
        export PUBLIC_SUB_NAME=PUBLIC_SUB_${AZP}
        export PRIV_SUB_NAME=PRIV_SUB_${AZP}
        _pub_sub=$(aws ec2 create-subnet --vpc-id $VPC_ID_VALUE --cidr-block 10.0.${x}.0/20 --availability-zone ${az} --query Subnet.SubnetId --output text)
        declare "PUBLIC_SUB_${AZP}=$_pub_sub"
        echo "Creating the Public Subnet ${!PUBLIC_SUB_NAME} in availability zone $az" 2>&1 |tee -a "$CLUSTER_LOG"
        aws ec2 create-tags --resources ${!PUBLIC_SUB_NAME} --tags Key=Name,Value=$CLUSTER_NAME-public >> "$CLUSTER_LOG" 2>&1
        x=$(($x+16))
        AZ_PUB_ARRAY+=(${!PUBLIC_SUB_NAME})
        _priv_sub=$(aws ec2 create-subnet --vpc-id $VPC_ID_VALUE --cidr-block 10.0.${y}.0/20 --availability-zone ${az} --query Subnet.SubnetId --output text)
        declare "PRIV_SUB_${AZP}=$_priv_sub"
        echo "Creating the Private Subnet ${!PRIV_SUB_NAME} in availability zone $az" 2>&1 |tee -a "$CLUSTER_LOG"
        aws ec2 create-tags --resources ${!PRIV_SUB_NAME} --tags Key=Name,Value=$CLUSTER_NAME-private >> "$CLUSTER_LOG" 2>&1
        y=$(($y+16))
        AZ_PRIV_ARRAY+=(${!PRIV_SUB_NAME})
        AZ_PAIRED_ARRAY+=([${!PUBLIC_SUB_NAME}]=${!PRIV_SUB_NAME})
done
#
IGW=$(aws ec2 create-internet-gateway --query InternetGateway.InternetGatewayId --output text)

echo "Creating the IGW: " $IGW 2>&1 |tee -a "$CLUSTER_LOG"
aws ec2 attach-internet-gateway --vpc-id $VPC_ID_VALUE --internet-gateway-id $IGW
aws ec2 create-tags --resources $IGW --tags Key=Name,Value=$CLUSTER_NAME-IGW
#
PUBLIC_RT_ID=$(aws ec2 create-route-table --no-cli-pager --vpc-id $VPC_ID_VALUE --query RouteTable.RouteTableId --output text)
echo "Creating the Public Route Table: " $PUBLIC_RT_ID 2>&1 |tee -a "$CLUSTER_LOG"
aws ec2 create-route --route-table-id $PUBLIC_RT_ID --destination-cidr-block 0.0.0.0/0 --gateway-id $IGW >> "$CLUSTER_LOG" 2>&1
aws ec2 create-tags --resources $PUBLIC_RT_ID --tags Key=Name,Value=$CLUSTER_NAME-public-rtb
#
i=1
for pubsnt in "${!AZ_PAIRED_ARRAY[@]}"
        do
        aws ec2 associate-route-table --subnet-id $pubsnt --route-table-id $PUBLIC_RT_ID >> "$CLUSTER_LOG" 2>&1
        EIP_ADDRESS=$(aws ec2 allocate-address --domain vpc --query AllocationId --output text)
        NAT_GATEWAY_ID=$(aws ec2 create-nat-gateway --subnet-id $pubsnt --allocation-id $EIP_ADDRESS --query NatGateway.NatGatewayId --output text)
        echo "EIP_ADDRESS " $EIP_ADDRESS >> "$CLUSTER_LOG" 2>&1
        echo "Creating the NGW: " $NAT_GATEWAY_ID 2>&1 |tee -a "$CLUSTER_LOG"
        echo "Waiting for 120 sec. NGW to warm up " 2>&1 |tee -a "$CLUSTER_LOG"
        sleep_120
        aws ec2 create-tags --resources $EIP_ADDRESS  --resources $NAT_GATEWAY_ID --tags Key=Name,Value=$CLUSTER_NAME-NAT-GW
        PRIVATE_RT_ID=$(aws ec2 create-route-table --no-cli-pager --vpc-id $VPC_ID_VALUE --query RouteTable.RouteTableId --output text)
        echo "Creating the Private Route Table: " $PRIVATE_RT_ID 2>&1 |tee -a "$CLUSTER_LOG"
        aws ec2 create-route --route-table-id $PRIVATE_RT_ID --destination-cidr-block 0.0.0.0/0 --gateway-id $NAT_GATEWAY_ID >> "$CLUSTER_LOG" 2>&1
        aws ec2 associate-route-table --subnet-id ${AZ_PAIRED_ARRAY[$pubsnt]} --route-table-id $PRIVATE_RT_ID >> "$CLUSTER_LOG" 2>&1
        aws ec2 create-tags --resources $PRIVATE_RT_ID $EIP_ADDRESS --tags Key=Name,Value=$CLUSTER_NAME-private-rtb${i} >> "$CLUSTER_LOG" 2>&1
        i=$(($i+1))
done
unset i
#
echo "#" 2>&1 |tee -a "$CLUSTER_LOG"
echo "VPC creation ... done! " 2>&1 |tee -a "$CLUSTER_LOG"
echo "#" 2>&1 |tee -a "$CLUSTER_LOG"
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Main Menu - Installing a Public ROSA (Single-Zone)
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
HCP_Public() {
#set -x
NOW=$(date +"%y%m%d%H%M")
CLUSTER_NAME=${1:-gm-$NOW}
CLUSTER_LOG=$INSTALL_DIR/$CLUSTER_NAME.log
touch $CLUSTER_LOG
PREFIX=${2:-$CLUSTER_NAME}
stats_begin_rosa_install hcp_single
BILLING_ID=$(rosa whoami|grep "AWS Account ID:"|awk '{print $4}' || true)
#
[[ -z "${LAB_RETURN_ON_COMPLETE:-}" ]] && prompt_openshift_version_optional "ROSA HCP (Single-AZ)" yes rosa
aws configure
echo "#"
echo "# Start installing ROSA cluster $CLUSTER_NAME in a Single-AZ ..." 2>&1 |tee -a "$CLUSTER_LOG"
#
SingleAZ_VPC || return 1
#
echo "# Creating OCM role ..." 2>&1 |tee -a "$CLUSTER_LOG"
Ensure_OCM_Role
echo "# Going to create account and operator roles ..." 2>&1 |tee -a "$CLUSTER_LOG"
rosa create account-roles --hosted-cp --force-policy-creation --prefix $PREFIX -m auto -y >> "$CLUSTER_LOG" 2>&1 || { step_failed "rosa create account-roles (VPC ${VPC_ID_VALUE}, log ${CLUSTER_LOG})"; return 1; }
Get_Account_Role_ARNs HCP-ROSA- || return 1
Require_Oidc_Id
echo "Creating the OIDC config" $OIDC_ID 2>&1 |tee -a "$CLUSTER_LOG"
echo "OIDC_ID " $OIDC_ID >> "$CLUSTER_LOG" 2>&1
echo "Creating operator-roles" >> "$CLUSTER_LOG" 2>&1
rosa create operator-roles --hosted-cp --prefix $PREFIX --oidc-config-id $OIDC_ID --installer-role-arn $INSTALL_ARN -m auto -y >> "$CLUSTER_LOG" 2>&1 || { step_failed "rosa create operator-roles (VPC ${VPC_ID_VALUE}, log ${CLUSTER_LOG})"; return 1; }
SUBNET_IDS=$PRIV_SUB_2a","$PUBLIC_SUB_2a
#
echo "Creating ROSA cluster " 2>&1 |tee -a "$CLUSTER_LOG"
#
rosa create cluster -c $CLUSTER_NAME --sts --hosted-cp ${ROSA_CREATE_VERSION_ARGS} --compute-machine-type $DEF_MACHINE_TYPE --role-arn $INSTALL_ARN --support-role-arn $SUPPORT_ARN --worker-iam-role $WORKER_ARN --operator-roles-prefix $PREFIX --oidc-config-id $OIDC_ID --billing-account $BILLING_ID --subnet-ids=$SUBNET_IDS -m auto -y >> "$CLUSTER_LOG" 2>&1 || OPSIDIDITAGAIN_REM_INST
#
echo "Appending rosa installation logs to ${CLUSTER_LOG} " 2>&1 |tee -a "$CLUSTER_LOG"
if ! rosa logs install -c $CLUSTER_NAME --watch >> "$CLUSTER_LOG" 2>&1; then
  echo "Install log watch failed for ${CLUSTER_NAME}. The cluster was already created; leaving it in place. See ${CLUSTER_LOG}" | tee -a "$CLUSTER_LOG"
  stats_rosa_install_partial
  exit 1
fi
#
rosa describe cluster -c $CLUSTER_NAME >> "$CLUSTER_LOG" 2>&1
#
echo "Creating the cluster-admin user" 2>&1 |tee -a "$CLUSTER_LOG"
rosa create admin --cluster=$CLUSTER_NAME 2>&1 |tee -a "$CLUSTER_LOG"
#
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
#
option_picked_green "Done!!! " 2>&1 |tee -a "$CLUSTER_LOG"
option_picked_green "Cluster " $CLUSTER_NAME " has been installed and is now up and running" 2>&1 |tee -a "$CLUSTER_LOG"
option_picked_green "Please allow a few minutes before to login, for additional information check the $CLUSTER_LOG file" 2>&1 |tee -a "$CLUSTER_LOG"
#
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
if [[ "${LAB_RETURN_ON_COMPLETE:-}" == "yes" ]]; then
  stats_complete_rosa_install_ok
  return 0
fi
stats_complete_rosa_install_ok
Fine
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Main Menu - Installing a Public ROSA (Single-Zone)
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
Classic_Public() {
#set -x
NOW=$(date +"%y%m%d%H%M")
CLUSTER_NAME=${1:-gm-$NOW}
CLUSTER_LOG=$INSTALL_DIR/$CLUSTER_NAME.log
touch $CLUSTER_LOG
PREFIX=${2:-$CLUSTER_NAME}
stats_begin_rosa_install rosa_classic
BILLING_ID=$(rosa whoami|grep "AWS Account ID:"|awk '{print $4}' || true)
#
prompt_openshift_version_optional "ROSA Classic" no rosa
aws configure
echo "#"
echo "# Start installing ROSA cluster $CLUSTER_NAME in a Single-AZ ..." 2>&1 |tee -a "$CLUSTER_LOG"
#
SingleAZ_VPC
#
echo "# Creating OCM role ..." 2>&1 |tee -a "$CLUSTER_LOG"
Ensure_OCM_Role
echo "# Going to create account and operator roles ..." 2>&1 |tee -a "$CLUSTER_LOG"
rosa create account-roles --force-policy-creation --prefix $PREFIX -m auto -y >> "$CLUSTER_LOG" 2>&1
Get_Account_Role_ARNs 
Require_Oidc_Id
echo "Creating the OIDC config" $OIDC_ID 2>&1 |tee -a "$CLUSTER_LOG"
echo "OIDC_ID " $OIDC_ID >> "$CLUSTER_LOG" 2>&1
echo "Creating operator-roles" >> "$CLUSTER_LOG" 2>&1
rosa create operator-roles --prefix $PREFIX --oidc-config-id $OIDC_ID --installer-role-arn $INSTALL_ARN -m auto -y >> "$CLUSTER_LOG" 2>&1
SUBNET_IDS=$PRIV_SUB_2a","$PUBLIC_SUB_2a
#
echo "Creating ROSA cluster " 2>&1 |tee -a "$CLUSTER_LOG"
#
rosa create cluster -c $CLUSTER_NAME --sts ${ROSA_CREATE_VERSION_ARGS} --compute-machine-type $DEF_MACHINE_TYPE --role-arn $INSTALL_ARN --support-role-arn $SUPPORT_ARN --worker-iam-role $WORKER_ARN --operator-roles-prefix $PREFIX --oidc-config-id $OIDC_ID --billing-account $BILLING_ID --subnet-ids=$SUBNET_IDS -m auto -y >> "$CLUSTER_LOG" 2>&1 || OPSIDIDITAGAIN_REM_INST
#
echo "Appending rosa installation logs to ${CLUSTER_LOG} " 2>&1 |tee -a "$CLUSTER_LOG"
if ! rosa logs install -c $CLUSTER_NAME --watch >> "$CLUSTER_LOG" 2>&1; then
  echo "Install log watch failed for ${CLUSTER_NAME}. The cluster was already created; leaving it in place. See ${CLUSTER_LOG}" | tee -a "$CLUSTER_LOG"
  stats_rosa_install_partial
  exit 1
fi
#
rosa describe cluster -c $CLUSTER_NAME >> "$CLUSTER_LOG" 2>&1
#
echo "Creating the cluster-admin user" 2>&1 |tee -a "$CLUSTER_LOG"
rosa create admin --cluster=$CLUSTER_NAME 2>&1 |tee -a "$CLUSTER_LOG"
#
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
#
option_picked_green "Done!!! " 2>&1 |tee -a "$CLUSTER_LOG"
option_picked_green "Cluster " $CLUSTER_NAME " has been installed and is now up and running" 2>&1 |tee -a "$CLUSTER_LOG"
option_picked_green "Please allow a few minutes before to login, for additional information check the $CLUSTER_LOG file" 2>&1 |tee -a "$CLUSTER_LOG"
#
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
stats_complete_rosa_install_ok
Fine
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Main Menu - Installing a Public ROSA (Multi-Zone)
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
HCP_Public_MultiAZ() {
#set -x
NOW=$(date +"%y%m%d%H%M")
CLUSTER_NAME=${1:-gm-$NOW}
CLUSTER_LOG=$INSTALL_DIR/$CLUSTER_NAME.log
touch $CLUSTER_LOG
PREFIX=${2:-$CLUSTER_NAME}
stats_begin_rosa_install hcp_multi
BILLING_ID=$(rosa whoami|grep "AWS Account ID:"|awk '{print $4}' || true)
#
prompt_openshift_version_optional "ROSA HCP (Multi-AZ)" yes rosa
aws configure
echo "#"
echo "#"
echo "Start installing ROSA cluster $CLUSTER_NAME in a Multi-Zone ..." 2>&1 |tee -a "$CLUSTER_LOG"
echo "#"
#
if (( BASH_VERSINFO[0] < 4 )); then
  option_picked "Multi-AZ requires bash >= 4 (associative arrays). Install it (e.g. brew install bash) and re-run."
  return 1 2>/dev/null || exit 1
fi
declare -A AZ_PAIRED_ARRAY
AZ_LIST_FAILED=0
MultiAZ_VPC
[[ "${AZ_LIST_FAILED:-0}" == 1 ]] && return 1
#
echo "#" 2>&1 |tee -a "$CLUSTER_LOG"
echo "# Creating OCM role ..." 2>&1 |tee -a "$CLUSTER_LOG"
Ensure_OCM_Role
echo "Going to create account and operator roles ..." 2>&1 |tee -a "$CLUSTER_LOG"
rosa create account-roles --hosted-cp --force-policy-creation --prefix $PREFIX -m auto -y >> "$CLUSTER_LOG" 2>&1
Get_Account_Role_ARNs HCP-ROSA-
Require_Oidc_Id
echo "Creating the OIDC config" $OIDC_ID 2>&1 |tee -a "$CLUSTER_LOG"
echo "OIDC_ID " $OIDC_ID >> "$CLUSTER_LOG" 2>&1
echo "Creating operator-roles" >> "$CLUSTER_LOG" 2>&1
rosa create operator-roles --hosted-cp --prefix $PREFIX --oidc-config-id $OIDC_ID --installer-role-arn $INSTALL_ARN -m auto -y >> "$CLUSTER_LOG" 2>&1
# I worker node vivono nelle subnet private; le subnet pubbliche servono solo ai NAT Gateway. ROSA le individua autonomamente dalla VPC tramite i tag
# kubernetes.io/role/internal-elb.
# "To create a Multi-AZ cluster, specify multi-az in the command and the private subnet IDs for each private subnet you want to deploy to."
SUBNET_IDS=$(IFS=','; echo "${AZ_PRIV_ARRAY[*]}")
#
echo "Creating ROSA cluster " 2>&1 |tee -a "$CLUSTER_LOG"
echo "" >> "$CLUSTER_LOG" 2>&1
#echo "rosa create cluster -c $CLUSTER_NAME --sts --hosted-cp --multi-az --compute-machine-type $DEF_MACHINE_TYPE --region ${AWS_REGION} --role-arn $INSTALL_ARN --support-role-arn $SUPPORT_ARN --worker-iam-role $WORKER_ARN --operator-roles-prefix $PREFIX --oidc-config-id $OIDC_ID --billing-account $BILLING_ID --subnet-ids=$SUBNET_IDS -m auto -y" >> "$CLUSTER_LOG" 2>&1
rosa create cluster -c $CLUSTER_NAME --sts --hosted-cp --multi-az ${ROSA_CREATE_VERSION_ARGS} --compute-machine-type $DEF_MACHINE_TYPE --region ${AWS_REGION} --role-arn $INSTALL_ARN --support-role-arn $SUPPORT_ARN --worker-iam-role $WORKER_ARN --operator-roles-prefix $PREFIX --oidc-config-id $OIDC_ID --billing-account $BILLING_ID --subnet-ids=$SUBNET_IDS -m auto -y >> "$CLUSTER_LOG" 2>&1 || OPSIDIDITAGAIN_REM_INST
#
echo "Appending rosa installation logs to ${CLUSTER_LOG} " 2>&1 |tee -a "$CLUSTER_LOG"
if ! rosa logs install -c $CLUSTER_NAME --watch >> "$CLUSTER_LOG" 2>&1; then
  echo "Install log watch failed for ${CLUSTER_NAME}. The cluster was already created; leaving it in place. See ${CLUSTER_LOG}" | tee -a "$CLUSTER_LOG"
  stats_rosa_install_partial
  exit 1
fi
#
rosa describe cluster -c $CLUSTER_NAME >> "$CLUSTER_LOG" 2>&1
#
echo "Creating the cluster-admin user" 2>&1 |tee -a "$CLUSTER_LOG"
rosa create admin --cluster=$CLUSTER_NAME 2>&1 |tee -a "$CLUSTER_LOG"
#
echo "#" 2>&1 |tee -a "$CLUSTER_LOG"
normal=$(echo "\033[m")
menu=$(echo "\049[92m") #Green
#
option_picked_green "Done!!! " 2>&1 |tee -a "$CLUSTER_LOG"
option_picked_green "Cluster " $CLUSTER_NAME " has been installed and is now up and running" 2>&1 |tee -a "$CLUSTER_LOG"
option_picked_green "Please allow a few minutes before to login, for additional information check the $CLUSTER_LOG file" 2>&1 |tee -a "$CLUSTER_LOG"
#
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
stats_complete_rosa_install_ok
Fine
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Main Menu - Installing a Private ROSA (Single-AZ) with Jump Host
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
HCP_Private() { 
#set -x
NOW=$(date +"%y%m%d%H%M")
CLUSTER_NAME=${1:-gm-$NOW}
CLUSTER_LOG=$INSTALL_DIR/$CLUSTER_NAME.log
touch $CLUSTER_LOG
PREFIX=${2:-$CLUSTER_NAME}
stats_begin_rosa_install hcp_private
BILLING_ID=$(rosa whoami|grep "AWS Account ID:"|awk '{print $4}' || true)
#
prompt_openshift_version_optional "ROSA HCP (Private)" yes rosa
aws configure
echo "#"
echo "#"
echo "Start installing a Private ROSA cluster $CLUSTER_NAME in a Single-AZ  with JUMP HOST ..." 2>&1 |tee -a "$CLUSTER_LOG"
#JUMP_HOST_STAT="ON"
echo "JUMP_HOST ON" >> "$CLUSTER_LOG" 2>&1
#
SingleAZ_VPC
# 
echo "# Creating OCM role ..." 2>&1 |tee -a "$CLUSTER_LOG"
Ensure_OCM_Role
echo "Going to create account and operator roles ..." 2>&1 |tee -a "$CLUSTER_LOG"
rosa create account-roles --hosted-cp --force-policy-creation --prefix $PREFIX -m auto -y >> "$CLUSTER_LOG" 2>&1
Get_Account_Role_ARNs HCP-ROSA-
Require_Oidc_Id
echo "Creating the OIDC config" $OIDC_ID 2>&1 |tee -a "$CLUSTER_LOG"
echo "OIDC_ID " $OIDC_ID >> "$CLUSTER_LOG" 2>&1
echo "Creating operator-roles" >> "$CLUSTER_LOG" 2>&1
rosa create operator-roles --hosted-cp --prefix $PREFIX --oidc-config-id $OIDC_ID --installer-role-arn $INSTALL_ARN -m auto -y >> "$CLUSTER_LOG" 2>&1
SUBNET_IDS=$PRIV_SUB_2a
#
echo "Creating a Private ROSA cluster " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " >> "$CLUSTER_LOG" 2>&1

rosa create cluster -c $CLUSTER_NAME --sts --hosted-cp --private ${ROSA_CREATE_VERSION_ARGS} --compute-machine-type $DEF_MACHINE_TYPE --role-arn $INSTALL_ARN --support-role-arn $SUPPORT_ARN --worker-iam-role $WORKER_ARN --operator-roles-prefix $PREFIX --oidc-config-id $OIDC_ID --billing-account $BILLING_ID  --subnet-ids=$SUBNET_IDS -m auto -y >> "$CLUSTER_LOG" 2>&1 || OPSIDIDITAGAIN_REM_INST
#
#rosa create cluster -c $CLUSTER_NAME --sts --hosted-cp  --private --compute-machine-type $DEF_MACHINE_TYPE --role-arn $INSTALL_ARN --support-role-arn $SUPPORT_ARN --worker-iam-role $WORKER_ARN --operator-roles-prefix $PREFIX --oidc-config-id $OIDC_ID --billing-account $BILLING_ID --properties zero_egress:true --subnet-ids=$SUBNET_IDS -m auto -y >> "$CLUSTER_LOG" 2>&1
#
#
echo "Appending rosa installation logs to ${CLUSTER_LOG} " 2>&1 |tee -a "$CLUSTER_LOG"
if ! rosa logs install -c $CLUSTER_NAME --watch >> "$CLUSTER_LOG" 2>&1; then
  echo "Install log watch failed for ${CLUSTER_NAME}. The cluster was already created; leaving it in place. See ${CLUSTER_LOG}" | tee -a "$CLUSTER_LOG"
  stats_rosa_install_partial
  exit 1
fi
#
rosa describe cluster -c $CLUSTER_NAME >> "$CLUSTER_LOG" 2>&1
#
echo "Creating the cluster-admin user" 2>&1 |tee -a "$CLUSTER_LOG"
rosa create admin --cluster=$CLUSTER_NAME 2>&1 |tee -a "$CLUSTER_LOG"
#
# Going to grant access to any entities outside of the VPC, through VPC peering and transit gateway,
# by creating and attaching another security group to the PrivateLink endpoint to grant the necessary access
#
echo "Going to grant access to any entities outside of the VPC, through VPC peering and transit gateway,  by creating and attaching another security group to the PrivateLink endpoint to grant the necessary access" >> "$CLUSTER_LOG" 2>&1
_vpce_line=$(aws ec2 describe-vpc-endpoints --filters "Name=tag:api.openshift.com/id,Values=$(rosa describe cluster -c ${CLUSTER_NAME} -o yaml | grep '^id: ' | cut -d' ' -f2 || true)" --query 'VpcEndpoints[].[VpcEndpointId,VpcId]' --output text 2>>"$CLUSTER_LOG" || true)
read -r VPCE_ID VPC_ID <<< "${_vpce_line:-}" || true
if [[ -z "${VPCE_ID:-}" || -z "${VPC_ID:-}" || "$VPCE_ID" == "None" || "$VPC_ID" == "None" ]]; then
  echo "PrivateLink endpoint not ready — skipping the extra API security group. Cluster ${CLUSTER_NAME} is already created. See ${CLUSTER_LOG}" | tee -a "$CLUSTER_LOG"
else
  SG_ID=$(aws ec2 create-security-group --description "Granting API access to ${CLUSTER_NAME} from outside of VPC" --group-name "${CLUSTER_NAME}-api-sg" --vpc-id "$VPC_ID" --output text 2>> "$CLUSTER_LOG" || true)
  export SG_ID
  if [[ -n "${SG_ID:-}" && "$SG_ID" != "None" ]]; then
    aws ec2 authorize-security-group-ingress --group-id "$SG_ID" --ip-permissions IpProtocol=tcp,FromPort=443,ToPort=443,IpRanges="[{CidrIp=0.0.0.0/0}]" >> "$CLUSTER_LOG" 2>&1 || true
    aws ec2 modify-vpc-endpoint --vpc-endpoint-id "$VPCE_ID" --add-security-group-ids "$SG_ID" >> "$CLUSTER_LOG" 2>&1 || true
  else
    echo "API security group was not created — continuing with the jump host. See ${CLUSTER_LOG}" | tee -a "$CLUSTER_LOG"
  fi
fi
#
echo "going to create the JUMP HOST instance" >> "$CLUSTER_LOG" 2>&1
Create_Jump_Host
#
echo "#" 2>&1 |tee -a "$CLUSTER_LOG"
normal=$(echo "\033[m")
menu=$(echo "\049[92m") #Green
#
option_picked_green "Done!!! " 2>&1 |tee -a "$CLUSTER_LOG"
option_picked_green "Cluster " $CLUSTER_NAME " has been installed and is now up and running" 2>&1 |tee -a "$CLUSTER_LOG"
option_picked_green "Please allow a few minutes before to login, for additional information check the $CLUSTER_LOG file" 2>&1 |tee -a "$CLUSTER_LOG"
#
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
stats_complete_rosa_install_ok
Fine
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Main Menu - Installing a Public ROSA (Single-AZ) with AWS Graviton2 (ARM)
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
HCP_Public_GRAVITON() {
#set -x
NOW=$(date +"%y%m%d%H%M")
CLUSTER_NAME=${1:-gm-$NOW}
CLUSTER_LOG=$INSTALL_DIR/$CLUSTER_NAME.log
touch $CLUSTER_LOG
PREFIX=${2:-$CLUSTER_NAME}
stats_begin_rosa_install hcp_graviton
BILLING_ID=$(rosa whoami|grep "AWS Account ID:"|awk '{print $4}' || true)
#   
prompt_openshift_version_optional "ROSA HCP (Graviton)" yes rosa
aws configure                                                               
echo "#"
echo "#"
echo "Start installing ROSA cluster $CLUSTER_NAME in a Single-AZ ..." 2>&1 |tee -a "$CLUSTER_LOG"
echo "#"                                                                    
#
SingleAZ_VPC
#
echo "# Creating OCM role ..." 2>&1 |tee -a "$CLUSTER_LOG"
Ensure_OCM_Role
echo "Going to create account and operator roles ..." 2>&1 |tee -a "$CLUSTER_LOG"
rosa create account-roles --hosted-cp --force-policy-creation --prefix $PREFIX -m auto -y >> "$CLUSTER_LOG" 2>&1
Get_Account_Role_ARNs HCP-ROSA-
Require_Oidc_Id
echo "Creating the OIDC config" $OIDC_ID 2>&1 |tee -a "$CLUSTER_LOG"
echo "OIDC_ID " $OIDC_ID >> "$CLUSTER_LOG" 2>&1
echo "Creating operator-roles" >> "$CLUSTER_LOG" 2>&1
rosa create operator-roles --hosted-cp --prefix $PREFIX --oidc-config-id $OIDC_ID --installer-role-arn $INSTALL_ARN -m auto -y >> "$CLUSTER_LOG" 2>&1 
SUBNET_IDS=$PRIV_SUB_2a","$PUBLIC_SUB_2a
#
echo "Creating ROSA cluster " 2>&1 |tee -a "$CLUSTER_LOG"
# 
rosa create cluster -c $CLUSTER_NAME --sts --hosted-cp ${ROSA_CREATE_VERSION_ARGS} --compute-machine-type $DEF_GRAVITON_MACHINE_TYPE --role-arn $INSTALL_ARN --support-role-arn $SUPPORT_ARN --worker-iam-role $WORKER_ARN --operator-roles-prefix $PREFIX --oidc-config-id $OIDC_ID --billing-account $BILLING_ID --subnet-ids=$SUBNET_IDS -m auto -y >> "$CLUSTER_LOG" 2>&1 || OPSIDIDITAGAIN_REM_INST
#
echo "Appending rosa installation logs to ${CLUSTER_LOG} " 2>&1 |tee -a "$CLUSTER_LOG"
if ! rosa logs install -c $CLUSTER_NAME --watch >> "$CLUSTER_LOG" 2>&1; then
  echo "Install log watch failed for ${CLUSTER_NAME}. The cluster was already created; leaving it in place. See ${CLUSTER_LOG}" | tee -a "$CLUSTER_LOG"
  stats_rosa_install_partial
  exit 1
fi
#
rosa describe cluster -c $CLUSTER_NAME >> "$CLUSTER_LOG" 2>&1
#
echo "Creating the cluster-admin user" 2>&1 |tee -a "$CLUSTER_LOG"
rosa create admin --cluster=$CLUSTER_NAME 2>&1 |tee -a "$CLUSTER_LOG"
# 
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
#
option_picked_green "Done!!! " 2>&1 |tee -a "$CLUSTER_LOG"
option_picked_green "Cluster " $CLUSTER_NAME " has been installed and is now up and running" 2>&1 |tee -a "$CLUSTER_LOG"
option_picked_green "Please allow a few minutes before to login, for additional information check the $CLUSTER_LOG file" 2>&1 |tee -a "$CLUSTER_LOG"
#
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
stats_complete_rosa_install_ok
Fine
} 
#
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Tools Menu - Removing ROSA 
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
Delete_One_HCP() {
#set -x
CHECK_GM="Delete_One_HCP"
CLUSTER_LIST=$(rosa list clusters|grep -i "hosted cp"|grep -v uninstalling|awk '{print $2}' || true)
echo ""
echo ""
if [ -n "$CLUSTER_LIST" ]; then
   COUNTER=0
   CLUSTER_COUNT=$(echo "$CLUSTER_LIST" | wc -w | tr -d ' ')
   echo "Current ROSA cluster list:"
   echo "$CLUSTER_LIST"
   echo ""
   echo ""
   echo -n  "Please pick one ROSA cluster from the above list or hit ENTER to quit: "
   read -r CLUSTER_NAME || true
	for a in $CLUSTER_LIST
    	do
		COUNTER=$((COUNTER + 1))
		if [ "$CLUSTER_NAME" == $a ]; then
		option_picked_green "Let's get started with " "$CLUSTER_NAME" " cluster"
                rosa describe cluster -c $CLUSTER_NAME > $CLUSTER_NAME.txt
		echo ""
		echo ""
		CLUSTER_LOG=$INSTALL_DIR/$CLUSTER_NAME.log
                echo "#" 2>&1 |tee -a "$CLUSTER_LOG"
                echo "# Start deleting ROSA cluster $CLUSTER_NAME, VPC, roles, etc. " 2>&1 |tee -a "$CLUSTER_LOG"
                echo "# Further details can be found in $CLUSTER_LOG LOG file" 2>&1 |tee -a "$CLUSTER_LOG"
                echo "#" 2>&1 |tee -a "$CLUSTER_LOG"
#
# Collecting a few cluster details
#
                OIDC_ID=$(grep 'OIDC Endpoint URL' "$CLUSTER_NAME.txt" | awk -F/ '{print $NF}' | awk '{print $1}' || true)
		DEPLOYMENT=$(cat $CLUSTER_NAME.txt |grep "Data Plane"|awk -F: '{print $2}'| xargs || true)
		DESIRED_NODES=$(cat $CLUSTER_NAME.txt |grep -i "Compute (desired)"|awk -F: '{print $2}'| xargs || true)
		CURRENT_NODES=$(cat $CLUSTER_NAME.txt |grep -i "Compute (current)"|awk -F: '{print $2}'| xargs || true)
		SUBN=$(cat $CLUSTER_NAME.txt |grep -i "Subnets"|awk -F: '{print $2}'|awk -F, '{print $1}'| xargs || true)
	        PRIVATE=$(cat $CLUSTER_NAME.txt|grep Private|awk -F: '{print $2}'|xargs || true)
# Removing Jump Host if any
		if  [ "$PRIVATE" == "Yes" ]; then
                JUMP_HOST="$CLUSTER_NAME"-jump-host
		JUMP_HOST_ID=$(aws ec2 describe-instances --filters Name=tag:Name,Values=$JUMP_HOST Name=instance-state-name,Values=pending,running,stopping,stopped --query "Reservations[*].Instances[*].InstanceId" --output text)
        		if [[ $JUMP_HOST_ID ]]
        		then
        		 JUMP_HOST_KEY=$(aws ec2 describe-instances --instance-ids $JUMP_HOST_ID --query "Reservations[0].Instances[0].KeyName" --output text || true)
        		 echo "Deleting the Jump Host (ID) " "$JUMP_HOST_ID" 2>&1 |tee -a "$CLUSTER_LOG"
        		 aws ec2 terminate-instances --no-cli-pager --instance-ids $JUMP_HOST_ID >> "$CLUSTER_LOG" 2>&1
        		 echo "Deleting the key-pair named " "$JUMP_HOST_KEY" 2>&1 |tee -a "$CLUSTER_LOG"
        		 aws ec2 delete-key-pair --no-cli-pager  --key-name "$JUMP_HOST_KEY" >> "$CLUSTER_LOG" 2>&1 || true
        		 if [[ -f "$JUMP_HOST_KEY" ]]; then mv -f "$JUMP_HOST_KEY" /tmp || true; fi
        		else
        		 echo ""
        		fi
                else
                        echo ""
                fi
# Find VPC_ID
		VPC_ID=$(aws ec2 describe-subnets --subnet-ids $SUBN --query 'Subnets[0].VpcId' --output text || true)
		PREFIX=$CLUSTER_NAME
                echo "Cluster " $CLUSTER_NAME "is a" $DEPLOYMENT "deployment with " $CURRENT_NODES " of " $DESIRED_NODES " nodes within the AWS VPC " $VPC_ID 2>&1 |tee -a "$CLUSTER_LOG"
		OWN_SUBNETS=$(rosa describe cluster -c $CLUSTER_NAME -o json | jq -r '.aws.subnet_ids[]?' || true)
		echo "Operator roles prefix: " $PREFIX
# removing the cluster
		echo "Running \"rosa delete cluster\"" 2>&1 |tee -a "$CLUSTER_LOG"
		rosa delete cluster -c $CLUSTER_NAME --yes >> "$CLUSTER_LOG" 2>&1
		echo "Running \"rosa logs unistall\"" 2>&1 |tee -a "$CLUSTER_LOG"
		rosa logs uninstall -c $CLUSTER_NAME --watch >> "$CLUSTER_LOG" 2>&1
# removing operator roles
		echo "Deleting operator-roles" 2>&1 |tee -a "$CLUSTER_LOG"
		rosa delete operator-roles --prefix $PREFIX -m auto -y >> "$CLUSTER_LOG" 2>&1
# removing OIDC
		echo "Deleting OIDC " $OIDC_ID 2>&1 |tee -a "$CLUSTER_LOG"
		rosa delete oidc-provider --oidc-config-id "$OIDC_ID" -m auto -y >> "$CLUSTER_LOG" 2>&1
# removing account roles
		echo "Deleting account-roles " 2>&1 |tee -a "$CLUSTER_LOG"
		rosa delete account-roles --prefix $PREFIX -m auto -y  >> "$CLUSTER_LOG" 2>&1
# removing the VPC: only now, the cluster needs its NAT GW to uninstall
#
		if Vpc_Is_In_Use "$CLUSTER_NAME" "$VPC_ID"; then
			echo "WARNING: VPC $VPC_ID is still in use (or it cannot be verified): NGW, IGW, route tables and VPC are kept" 2>&1 |tee -a "$CLUSTER_LOG"
			Delete_Cluster_Subnets "$VPC_ID" yes $OWN_SUBNETS
			Delete_Cluster_Security_Groups "$CLUSTER_NAME" "$VPC_ID"
		elif Delete_VPC; then
			option_picked_green "VPC ${VPC_ID} deleted !" 2>&1 |tee -a "$CLUSTER_LOG"
		else
			option_picked "VPC ${VPC_ID} NOT completely deleted: check the messages above, then retry with Tools -> 7" 2>&1 |tee -a "$CLUSTER_LOG"
		fi
		echo " "
		option_picked_green "ROSA cluster $CLUSTER_NAME deleted !" 2>&1 |tee -a "$CLUSTER_LOG"
		mv "$CLUSTER_LOG" /tmp
		mv "$CLUSTER_NAME".txt /tmp
		CURRENT_VPC=$(aws ec2 describe-vpcs|grep -i VpcId|wc -l || true)
		CURRENT_HCP=$(rosa list clusters  2>> /tmp/ciccio |grep -v "No clusters"|grep -v ID|grep -v WARN| wc -l || true)
	else
		if [ "$COUNTER" -eq "$CLUSTER_COUNT" ]; then option_picked "This option doesn't match with $a or simply no ROSA cluster was chosen from the above list, returning to the Tools menu !"
                else
                	echo ""
                fi
        fi
	done
else
option_picked "Unfortunately there are NO ROSA clusters in this account"
fi
#
echo "" 
echo ""
ppp=x
echo "Press ENTER to go back to the Menu"
read -r ppp || true
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Terraform Menu - Installing a Public ROSA (Multi-Zone) with Terraform
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
HCP_Public_Terraform() {
#set -xe
#PICK_ROSA_VERSION
stats_begin_rosa_install hcp_terraform
TERRAFORM_CLI
RH_OFFLINE_TOKEN
TERRAFORM_HOME=$INSTALL_DIR/terraform-cluster
CLUSTER_NAME=tf_rosa
CLUSTER_LOG=$TERRAFORM_HOME/$CLUSTER_NAME.log
cd $TERRAFORM_HOME
terraform init && terraform validate 2>&1 |tee -a "$CLUSTER_LOG"
#terraform apply -auto-approve 2>&1 |tee -a "$CLUSTER_LOG"
if terraform apply 2>&1 |tee -a "$CLUSTER_LOG"; then
  stats_complete_rosa_install_ok
else
  stats_workflow_result "rosa_install" fail "flavor=hcp_terraform"
  trap - RETURN
fi
cd ..
CURRENT_VPC=$(aws ec2 describe-vpcs|grep -i VpcId|wc -l || true)
CURRENT_HCP=$(rosa list clusters  2>> /tmp/ciccio |grep -v "No clusters"|grep -v ID|grep -v WARN| wc -l || true)
sleep_5
        echo "" 
        echo ""
        ppp=x
        echo "Press ENTER to go back to the Menu"
        read -r ppp
}
#
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Terraform Menu - Delete ROSA cluster with Terraform
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
Delete_HCP_Public_Terraform() {
#set -e
TERRAFORM_CLI
#RH_OFFLINE_TOKEN#
TERRAFORM_HOME=$INSTALL_DIR/terraform-cluster
CLUSTER_NAME=tf_rosa
CLUSTER_LOG=$TERRAFORM_HOME/$CLUSTER_NAME.log
cd $TERRAFORM_HOME
#terraform destroy -auto-approve 2>&1 |tee -a "$CLUSTER_LOG"
terraform destroy 2>&1 |tee -a "$CLUSTER_LOG"
cd ..
CURRENT_VPC=$(aws ec2 describe-vpcs|grep -i VpcId|wc -l || true)
CURRENT_HCP=$(rosa list clusters  2>> /tmp/ciccio |grep -v "No clusters"|grep -v ID|grep -v WARN| wc -l || true)
sleep_5
        ppp=x
        echo "Press ENTER to go back to the Menu"
        read -r ppp
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Tools Menu - Check ROSA available Regions
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
HCP_REGIONS() {
AWS_REGION=$(aws configure get region 2>/dev/null || true)
AWS_REG_LIST=$(rosa list regions --hosted-cp|grep -v SUPPORT| awk '{print $1}' || true)
#
echo " "
echo "HCP available AWS Regions are:"
echo " "
printf "%s\n"  $AWS_REG_LIST
#
REG_CHECK=$( printf "%s\n"  "$AWS_REG_LIST" | grep "$AWS_REGION" || true)
if [ "$REG_CHECK" == "$AWS_REGION" ]; then
        echo " "
        echo " "
        option_picked_green "HCP service is available in your current AWS Region \"$AWS_REGION\" "
        echo " "
        echo " "
else
        echo " "
        echo " "
        option_picked "Unfortunaley your current AWS Region \"$AWS_REGION\" is NOT supported yet"
        echo " "
        echo " "

fi
        ppp=x
        echo "Press ENTER to go back to the Menu"
        read -r ppp
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Tools Menu - Install/Update AWS CLI
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
AWS_CLI() {
#set -x
if [ "$OS" == "Darwin" ]; then
VAR3="AWS_Darwin"
echo $VAR3 "-->" ${!VAR3}
if [ -x "$(command -v /usr/local/bin/aws)" ]
then
    # AWS CLI is installed, check for updates
    option_picked_green "AWS CLI is already installed. Checking for updates..."
    curl -L0 ${!VAR3} -o "AWSCLIV2.pkg"
    sudo installer -pkg AWSCLIV2.pkg -target /
aws --version
    option_picked_green "AWS CLI update completed."
    rm -rf AWSCLIV2.pkg
else
   echo " "
   echo " "
   echo " "
   echo " "
   echo " "
   echo " ###########################################################################"
   echo " #                                                                         #"
   echo " # Checking prerequisites: AWS CLI is NOT installed ...                     #"
   echo " # going to download and install the latest version !                      #"
   echo " #                                                                         #"
   echo " ###########################################################################"
    dirname='/usr/local/aws-cli'
    if [ -d $dirname ]; then sudo rm -rf $dirname; fi
    # Download and install AWS CLI
    curl -L0 ${!VAR3} -o "AWSCLIV2.pkg"
    sudo installer -pkg AWSCLIV2.pkg -target /
    # Clean up
    rm -rf AWSCLIV2.pkg
    # Verify the installation
    echo "Verifying AWS CLI installation..."
    aws --version
    option_picked_green "AWS CLI installation completed."
	AWS_REGION=$(aws configure get region 2>/dev/null || true)
	CURRENT_VPC=$(aws ec2 describe-vpcs|grep -i VpcId|wc -l || true)
    fi
fi
if [ "$OS" == "Linux" ]; then
_arc=$ARC
[[ "$ARC" == "arm64" ]] && _arc=aarch64
VAR3="AWS_${OS}_${_arc}"
if [[ -z "${!VAR3:-}" ]]; then
  echo "No AWS CLI download URL for ${VAR3} (uname -m=${ARC})."
  return 1
fi
echo $VAR3 "-->" ${!VAR3}
# Check if AWS CLI is installed
if [ -x "$(command -v /usr/local/bin/aws)" ]
then
    # AWS CLI is installed, check for updates
    option_picked_green "AWS CLI is already installed. Checking for updates..."
    curl -L0 ${!VAR3} -o "awscliv2.zip"
    unzip awscliv2.zip
    sudo ./aws/install --bin-dir /usr/local/bin --install-dir /usr/local/aws-cli --update
    aws --version
    option_picked_green "AWS CLI update completed."
    rm -rf aws awscliv2.zip
else
   echo " "
   echo " "
   echo " "
   echo " "
   echo " "
   echo " ###########################################################################"
   echo " #                                                                         #"
   echo " # Checking prerequisites: AWS CLI is NOT installed ...                     #"
   echo " # going to download and install the latest version !                      #"
   echo " #                                                                         #"
   echo " ###########################################################################"
    dirname='/usr/local/aws-cli'
    if [ -d $dirname ]; then sudo rm -rf $dirname; fi
    # Download and install AWS CLI
    curl -L0 ${!VAR3} -o "awscliv2.zip"
    unzip -u awscliv2.zip
    sudo ./aws/install --bin-dir /usr/local/bin --install-dir /usr/local/aws-cli --update
    #sudo ./aws/install
    # Clean up
    rm -rf aws awscliv2.zip
    # Verify the installation
    echo "Verifying AWS CLI installation..."
    aws --version
    option_picked_green "AWS CLI installation completed."
	AWS_REGION=$(aws configure get region 2>/dev/null || true)
	CURRENT_VPC=$(aws ec2 describe-vpcs|grep -i VpcId|wc -l || true)
    fi
fi
Countdown
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Tools Menu - Option 3 - Install/Update ROSA CLI
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
ROSA_CLI() {
    VAR2="ROSA_${OS}"

    # Funzione interna per ottenere l'ultima versione da GitHub
    get_latest_rosa_version() {
        curl -fsSL https://api.github.com/repos/openshift/rosa/releases/latest \
        | grep '"tag_name":' | sed -E 's/.*"v([^"]+)".*/\1/' || true
    }

    # Nome asset della release GitHub in base a OS e architettura (formato: rosa_<os>_<arch>.zip)
    rosa_asset_name() {
        local os arch
        case "$(uname -s)" in
            Darwin) os=darwin ;;
            Linux)  os=linux ;;
            *) echo "Unsupported OS: $(uname -s)" >&2; return 1 ;;
        esac
        case "$(uname -m)" in
            arm64|aarch64) arch=arm64 ;;
            x86_64|amd64)  arch=amd64 ;;
            *) echo "Unsupported architecture: $(uname -m)" >&2; return 1 ;;
        esac
        echo "rosa_${os}_${arch}.zip"
    }

    if ! command -v unzip > /dev/null 2>&1; then
        echo "unzip is required to install the ROSA CLI: please install it (e.g. 'sudo dnf install unzip' or 'sudo apt install unzip') and retry."
        return 1
    fi

    LATEST=$(get_latest_rosa_version || true)
    if [[ -z "${LATEST:-}" ]]; then
        echo "Cannot read the latest ROSA CLI version from GitHub. Check the network or the API rate limit."
        return 1
    fi

    # Check if ROSA CLI is installed
    if [ -x "$(command -v /usr/local/bin/rosa)" ]; then
        INSTALLED=$(/usr/local/bin/rosa version | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)

        echo "ROSA CLI installed: $INSTALLED"
        echo "ROSA CLI latest:    $LATEST"

        if [ "$INSTALLED" != "$LATEST" ]; then
            echo " "
            echo " ###########################################################################"
            echo " # ROSA CLI update available. Updating from $INSTALLED to $LATEST ...       #"
            echo " ###########################################################################"

            # Determina architettura
            FILE=$(rosa_asset_name) || return 1

            # Scarica e installa
            curl -fLO "https://github.com/openshift/rosa/releases/download/v$LATEST/$FILE"
            unzip -o "$FILE" rosa || return 1

            # Backup della vecchia versione
            sudo mv /usr/local/bin/rosa /usr/local/bin/rosa_old_v.$INSTALLED
            sudo mv rosa /usr/local/bin/rosa
            rm -f "$FILE"

            echo -e "\033[01;32mROSA CLI updated to $LATEST!\033[00m"
        else
            echo -e "\033[01;32mROSA CLI is already up to date ($INSTALLED).\033[00m"
        fi

    else
        echo " "
        echo " ###########################################################################"
        echo " # ROSA CLI is NOT installed. Installing latest version $LATEST ...         #"
        echo " ###########################################################################"

        FILE=$(rosa_asset_name) || return 1

        curl -fLO "https://github.com/openshift/rosa/releases/download/v$LATEST/$FILE"
        unzip -o "$FILE" rosa || return 1
        [ -f /usr/local/bin/rosa ] && sudo mv /usr/local/bin/rosa /usr/local/bin/rosa_old_v.unknown
        sudo mv rosa /usr/local/bin/rosa
        rm -f "$FILE"

        echo -e "\033[01;32mROSA CLI installed successfully ($LATEST)!\033[00m"
    fi

    # Aggiornamento contatori HCP se necessario
    CURRENT_HCP=$(rosa list clusters 2>> /tmp/ciccio | grep -v "No clusters" | grep -v ID | grep -v WARN | wc -l || true)

}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Tools Menu - Option 4 - Install/Update OC CLI
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
OC_CLI() {
#set -xe
VAR1="OC_${OS}_${ARC}"
#
# Check if OC CLI is installed
if [ "$(which oc 2>&1 > /dev/null;echo $?)" == "0" ] 
 then 
        option_picked_green "OC CLI already installed"
 else 
   echo " "
   echo " "
   echo " "
   echo " "
   echo " "
   echo " ###########################################################################"
   echo " #                                                                         #"
   echo " # Checking prerequisites: OC CLI is NOT installed ...                     #"
   echo " # going to download and install the latest version !                      #"
   echo " #                                                                         #"
   echo " ###########################################################################"
        cd /tmp
        #rosa download oc
        #tar xvf openshift-client-linux.tar.gz
	curl -L0 ${!VAR1} --output openshift-client.tar.gz
        tar xvf openshift-client.tar.gz
        sudo mv oc /usr/local/bin/oc
        # Clean up
        rm -rf openshift-client.tar.gz README.md kubectl
        cd $INSTALL_DIR
        # Trigger the update
        rosa verify oc
        option_picked_green "OC CLI installation/update completed."
fi  
Countdown
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# JQ command-line JSON processor
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
JQ_CLI() {
#set -x
if [ "$OS" == "Darwin" ]; then
  if [ "$ARC" == "arm64" ]; then
    VAR4="JQ_Darwin_arm64"
  else
    VAR4="JQ_Darwin"
  fi
else
  VAR4="JQ_${OS}_${ARC}"
fi
echo $VAR4 "-->" ${!VAR4}
#
# Check if JQ CLI is installed
if [ "$(which jq 2>&1 > /dev/null;echo $?)" == "0" ]
 then
        option_picked_green "JQ is already installed"
 else
   echo " "
   echo " "
   echo " "
   echo " "
   echo " "
   echo " ###########################################################################"
   echo " #                                                                         #"
   echo " # Checking prerequisites: JQ is NOT installed ... 	                    #"
   echo " # going to download and install the latest version !                      #"
   echo " #                                                                         #"
   echo " ###########################################################################"
        cd /tmp
	curl -L0  -o jq-1.7.1 ${!VAR4} && chmod +x jq-1.7.1
        sudo mv jq-1.7.1 /usr/local/bin/jq
        # Clean up
        rm -rf jq-1.7.1
        cd $INSTALL_DIR
        # Trigger the update
        jq --version
        option_picked_green "JQ installation/update completed."
fi
Countdown
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
#  Install TERRAFORM CLIs
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
TERRAFORM_CLI() {
#set -xe
# Check if TERRAFORM CLI is installed
VARTERRA="TERRAFORM_${OS}_${ARC}"
if [ -x "$(command -v terraform)" ]
then
        TERRAFORM_VERSION=$(terraform version)
                echo " "
                echo " "
                #option_picked_green "Terraform CLI is already installed." $TERRAFORM_VERSION
                echo "Terraform CLI is already installed." $TERRAFORM_VERSION
else
   echo " "
   echo " ###########################################################################"
   echo " #                                                                         #"
   echo " # Warning: Terraform CLI is NOT installed ...                             #"
   echo " # Please download and install the latest version !                        #"
   echo " #                                                                         #"
   echo " ###########################################################################"
   curl -L0 ${!VARTERRA} --output terraform.tar.gz
   tar xvf terraform.tar.gz 
   sudo mv terraform /usr/local/bin/terraform
 # Clean up
   rm -rf terraform.tar.gz LICENSE.txt 
 # Verify the installation
   terraform version
   echo " "
   echo " "
   echo " "
   option_picked_green "The latest version of Terraform CLI has been installed."
   Countdown
fi
}
FORCE_INST_TERRAFORM_CLI() {
#set -xe
TERRAFORM_LATEST_VERSION=$(terraform version|grep "You can update by downloading"| awk -F'[^0-9]*' '{print $2"." $3"."$4}' || true)
echo "Latest Terraform CLI version is: " "$TERRAFORM_LATEST_VERSION"
TERRAFORM_Linux_aarch64=https://releases.hashicorp.com/terraform/"$TERRAFORM_LATEST_VERSION"/terraform_"$TERRAFORM_LATEST_VERSION"_linux_amd64.zip
TERRAFORM_Darwin_arm64=https://releases.hashicorp.com/terraform/"$TERRAFORM_LATEST_VERSION"/terraform_"$TERRAFORM_LATEST_VERSION"_darwin_arm64.zip
#ROSA_Winzoz=https://mirror.openshift.com/pub/openshift-v4/clients/rosa/latest/rosa-windows.zip
VARTERRA="TERRAFORM_${OS}_${ARC}"
   curl -L0 ${!VARTERRA} --output terraform.tar.gz
   tar xvf terraform.tar.gz
   sudo mv terraform /usr/local/bin/terraform
 # Clean up
   rm -rf terraform.tar.gz LICENSE.txt 
 # Verify the installation
   echo " "
   echo " "
   terraform version
   echo " "
   echo " "
   echo " "
   option_picked_green "The latest version of Terraform CLI has been installed."
Countdown
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Tools Menu - Option 5 - Install/Updat all CLIs (plus some additional check)
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
INSTALL_ALL_CLIs(){
#set -x
#
# Check if JQ CLI is installed
#
echo -ne "Checking JQ CLI ... "
if [ "$(which jq 2>&1 > /dev/null;echo $?)" == "0" ]
        then
                option_picked_green "JQ CLI already installed"
        else
                JQ_CLI
fi
#
#
# Check if AWS CLI is installed
#
echo -ne "Checking AWS CLI ... "
if [ "$(which aws 2>&1 > /dev/null;echo $?)" == "0" ]
        then
                option_picked_green "AWS CLI already installed"
        else
                set +e
                ( set -e; AWS_CLI )
                set -e
fi
#
#
# Check if TERRAFORM CLI is installed
#
echo -ne "Checking TERRAFORM CLI ... "
if [ "$(which terraform 2>&1 > /dev/null;echo $?)" == "0" ]
        then
                option_picked_green "Terraform CLI already installed"
        else
                TERRAFORM_CLI              
fi
#
# Check if ROSA CLI is installed && rosa login
#
echo -ne "Checking ROSA CLI ... "
if [ "$(which rosa 2>&1 > /dev/null;echo $?)" == "0" ]
 then
        if [[ "$(rosa whoami 2>&1)" =~ "User is not logged in to OCM" ]];
                then
                  option_picked "Warm remind: before to proceed with the ROSA cluster installation make sure you login to OCM/ROSA."
                  echo "Please follow this link to download your token from the Red Hat OCM Portal"; echo -e '\e]8;;https://console.redhat.com/openshift/token/rosa/show\e\\https://console.redhat.com/openshift/token/rosa/show\e]8;;\e\\'
                echo " "
                echo "Example:  "
                echo "rosa login --token=\"RtidhhrkjLjhgLjkhUUvuhJhbGciOiJIUzI1NiIsInR5cCIgOiAiSldUIiwia2lkIiA6ICJhZDUyMjdhMy1iY2ZkLTRjZjAtYTdiNi0zOTk4MzVhMDg1NjYifQ.eyJpYXQiOjE3MDQzOTE4NzAsImp0aSI6ImJjZTY1ZjQxLThiZDctNGQ2Ni04MjBkLWFlMTdkZWYxMzJhNiIsImlzcyI6Imh0dHBzOi8vc3NvLnJlZGhhdC5jb20vYXV0aC9yZWFsbXMvcmVkaGF0LWV4dGVybmFsIiwiYXVkIjoiaHR0cHM6Ly9zc28ucmVkaGF0LmNvbS9hdXRoL3JlYWxtcy9yZWRoYXQtZXh0ZXJuYWwiLCJzdWIiOiJmOjUyOGQ3NmZmLWY3MDgtNDNlZC04Y2Q1LWZlMTZmNGZlMGNlNjpyaC1lZS1nbW9sbG8iLCJ0eXAiOiJPZmZsaW5lIiwiYXpwIjoiY2xvdWQtc2VydmljZXMiLCJub25jZSI6IjY1MGYzOGUzLTBhYjgtNGY3NC1hNTQ0LTFkMzZiMjJlYzNmNyIsInNlc3Npb25fc3RhdGUiOiI5MDM3MTAzMS1jOWJlLTRkYjEtYTZhZC1hZTRjNWNmYjZiNDUiLCJzY29wZSI6Im9wZW5pZCBhcGkuaWFtLnNlcnZpY2VfYWNjb3VudHMgb2ZmbGluZV9hY2Nlc3MiLCJzaWQiOiI5MDM3MTAzMS1jOWJlLTRkYjEtYTZhZC1hZTRjNWNmYjZiNDUifQ.Ne600xRwKwkQmjkSt_V6HnhnKTZCGwrubrWj4XkkK5I\""
        else
                option_picked_green "ROSA CLI is already installed"
                echo -ne "Connected to OCP/ROSA ... "
                option_picked_green "OK"
                #
                # Check if OC CLI is installed
                #
                echo -ne "Checking OC CLI ... "
                if [ "$(which oc 2>&1 > /dev/null;echo $?)" == "0" ]
                then
			option_picked_green "OC CLI already installed"
                else
                        OC_CLI
                        echo " "
                        echo " "
                        echo " "
                        echo " "
                fi
        fi
 else
   set +e
   ( set -e; ROSA_CLI )
   set -e
                #
                # Check if OC CLI is installed
                #
                echo -ne "Checking OC CLI ..."
                if [ "$(which oc 2>&1 > /dev/null;echo $?)" == "0" ]
                then
                	option_picked_green "OC CLI already installed"
                else
                        OC_CLI
                        echo " "
                        echo " "
                        echo " "
                        echo " "
                fi
   echo " "
   echo " "
   echo " "
   option_picked "Warm remind: before to proceed with the ROSA cluster installation make sure you login to OCM/ROSA."
   echo "Please follow this link to download your token from the Red Hat OCM Portal"; echo -e '\e]8;;https://console.redhat.com/openshift/token/rosa/show\e\\https://console.redhat.com/openshift/token/rosa/show\e]8;;\e\\'
fi
   echo " "
   echo " "
   echo " "
   echo " "
   read -r -p "Press ENTER to continue" ppp
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Tools Menu - Option 6 - Delete one Cluster (the same as --> Delete_One_HCP)
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Tools Menu - Option 7 - Delete a single VPC (Delete_1_VPC)
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
Delete_1_VPC() {
#set -x
CHECK_GM="Delete_1_VPC"
STACK=$(aws cloudformation describe-stacks --stack-name rosa-network-stack-202533507458 --region $AWS_REGION --query 'Stacks[0].StackName' --output text 2>/dev/null || echo "")
CLUSTER_NAME=delete-vpc
CLUSTER_LOG=$INSTALL_DIR/$CLUSTER_NAME.log
VPC_LIST=$(aws ec2 describe-vpcs |grep -i vpcid|awk  '{print $2}'|awk -F\"  '{print $2}' || true)
if [ -n "$VPC_LIST" ]; then
   COUNTER=0
   VPC_COUNT=$(echo "$VPC_LIST" | wc -w | tr -d ' ')
   echo "Current VPCs:"
   echo $VPC_LIST
   echo ""
   echo ""
   echo -n  "Please pick one or hit ENTER to quit: "
   read -r VPC_ID || true
   for a in $VPC_LIST
    do
	COUNTER=$((COUNTER + 1))
	if [ "$VPC_ID" == $a ]; then
		echo  "Going to delete --> " "$VPC_ID"
		Vpc_Warn_Before_Delete "$VPC_ID" "${AWS_REGION:-$(aws configure get region 2>/dev/null)}"
		printf "Continue VPC delete? [y/N] "
		read -r _vpc_ok </dev/tty || _vpc_ok=n
		[[ "${_vpc_ok:-}" =~ ^[Yy]$ ]] || { echo "Aborted."; return 0; }
		Vpc_Eager_Drain_Egress_In_Vpc "$VPC_ID" "${AWS_REGION:-$(aws configure get region 2>/dev/null)}"
#
        	echo ""
        	echo "#############################################################################"
#
# checking if the VPC is associated to a CloudFormation stack
#
#
# Check if the VPC is associated with a CloudFormation stack
#
#
# Check if the VPC is associated with ANY CloudFormation stack
#

STACK_NAME=$(
aws cloudformation list-stacks \
    --region "$AWS_REGION" \
    --query "StackSummaries[?StackStatus!='DELETE_COMPLETE'].StackName" \
    --output text | tr '\t' '\n' | \
while read -r stack; do
    [[ -z "$stack" ]] && continue

    MATCH=$(aws cloudformation list-stack-resources \
        --stack-name "$stack" \
        --region "$AWS_REGION" \
        --query "StackResourceSummaries[?PhysicalResourceId=='$VPC_ID'].PhysicalResourceId" \
        --output text 2>/dev/null)

    if [[ "$MATCH" == "$VPC_ID" ]]; then
        echo "$stack"
        break
    fi
done
)
#
# Conditional deletion
#
_vpc_result=ok
_vpc_region="${AWS_REGION:-$(aws configure get region 2>/dev/null)}"
if [[ -n "$STACK_NAME" ]]; then
    Delete_Vpc_Full "$VPC_ID" || _vpc_result=failed
else
    echo "VPC $VPC_ID is NOT managed by ANY CloudFormation stack."
    echo "Proceeding with manual cleanup..."
    echo "Start deleting VPC ${VPC_ID} " 2>&1 |tee -a $CLUSTER_LOG
	# NOTE: waiting for the NAT-GW to die - se non crepa non andiamo da nessuna parte
	#
	#
	#
	echo "Waiting for NAT Gateway to be deleted..."
	Vpc_Delete_Nat_Gateways_And_Wait "$VPC_ID" "$_vpc_region"
#
#
#
#
echo " Checking for public Load Balancers in VPC $VPC_ID ..." | tee -a "$CLUSTER_LOG"
LB_ARNS=$(aws elbv2 describe-load-balancers \
    --query "LoadBalancers[?VpcId=='$VPC_ID'].LoadBalancerArn" \
    --output text)

if [ -n "$LB_ARNS" ]; then
    echo " Public Load Balancer found: $LB_ARNS" | tee -a "$CLUSTER_LOG"

	for LB in $LB_ARNS
	do
    	LISTENERS=$(aws elbv2 describe-listeners --load-balancer-arn "$LB" \
        --query "Listeners[].ListenerArn" --output text)
    	for L in $LISTENERS
		do
        	aws elbv2 delete-listener --listener-arn "$L"
    		done
    	aws elbv2 delete-load-balancer --load-balancer-arn "$LB"
    	aws elbv2 wait load-balancer-deleted --load-balancer-arns "$LB"
	done
else
    echo "No public Load Balancers found." | tee -a "$CLUSTER_LOG"
fi
                # ------------------------------------------------------------------

        	while read -r sg ; do aws ec2 delete-security-group --no-cli-pager --group-id $sg >> $CLUSTER_LOG 2>&1 || true; done < <(aws ec2 describe-security-groups --filters 'Name=vpc-id,Values='$VPC_ID | jq -r '.SecurityGroups[].GroupId') >> $CLUSTER_LOG 2>&1
        	while read -r acl ; do  aws ec2 delete-network-acl --no-cli-pager --network-acl-id $acl >> $CLUSTER_LOG 2>&1 || true; done < <(aws ec2 describe-network-acls --filters 'Name=vpc-id,Values='$VPC_ID| jq -r '.NetworkAcls[].NetworkAclId') >> $CLUSTER_LOG 2>&1
                while read -r vpcendpoint_id ; do aws ec2 delete-vpc-endpoints --no-cli-pager --vpc-endpoint-ids $vpcendpoint_id || true; done < <(aws ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$VPC_ID" --query 'VpcEndpoints[].VpcEndpointId' --output text | tr '\t' '\n') >> "$CLUSTER_LOG" 2>&1
        	while read -r subnet_id ; do aws ec2 delete-subnet --no-cli-pager --subnet-id "$subnet_id" >> $CLUSTER_LOG 2>&1 || true; done < <(aws ec2 describe-subnets --filters 'Name=vpc-id,Values='$VPC_ID | jq -r '.Subnets[].SubnetId') >> $CLUSTER_LOG 2>&1
#        	while read -r rt_id ; do aws ec2 delete-route-table --no-cli-pager --route-table-id $rt_id >> $CLUSTER_LOG 2>&1 || true; done < <(aws ec2 describe-route-tables --filters 'Name=vpc-id,Values='$VPC_ID |jq -r '.RouteTables[].RouteTableId') >> $CLUSTER_LOG 2>&1
Vpc_Delete_Non_Main_Route_Tables "$VPC_ID" "$_vpc_region"
#
# Detach and delete IGW
#
#                while read -r route_tables_id ; do aws ec2 delete-route-table --no-cli-pager --route-table-id $route_tables_id >> $CLUSTER_LOG 2>&1 || true; done < <(aws ec2 describe-route-tables --filters 'Name=vpc-id,Values='$VPC_ID |jq -r '.RouteTables[].RouteTableId') >> "$CLUSTER_LOG" 2>&1
		while read -r netinterfaces_id ; do aws ec2 detach-network-interface --force --attachment-id $netinterfaces_id || true; done < <(aws ec2 describe-network-interfaces  --filters 'Name=vpc-id,Values='$VPC_ID| jq -r '.NetworkInterfaces | .[] | .Attachment.AttachmentId') >> "$CLUSTER_LOG" 2>&1
                IG_2B_DELETED=$(aws ec2 describe-internet-gateways --filters 'Name=attachment.vpc-id,Values='$VPC_ID | jq -r ".InternetGateways[].InternetGatewayId" || true)
                if [[ -n "${IG_2B_DELETED:-}" && "$IG_2B_DELETED" != "null" ]]; then
                aws ec2 detach-internet-gateway --internet-gateway-id $IG_2B_DELETED --vpc-id $VPC_ID >> "$CLUSTER_LOG" 2>&1 || true
                aws ec2 delete-internet-gateway --no-cli-pager --internet-gateway-id $IG_2B_DELETED >> "$CLUSTER_LOG" 2>&1 || true
                fi
#
        	Vpc_Release_Elastic_Ips_In_Vpc "$VPC_ID" "$_vpc_region" >> "$CLUSTER_LOG" 2>&1 || true
        	aws ec2 delete-vpc --no-cli-pager --vpc-id=$VPC_ID >> $CLUSTER_LOG 2>&1 || true
		Vpc_Release_Nat_Eips "$VPC_ID" "$_vpc_region"
		_vpc_rc=0
		Vpc_State "$VPC_ID" "$_vpc_region" || _vpc_rc=$?
		_vpc_eips="${VPC_NAT_EIPS[$VPC_ID]:-}"
		[[ "$_vpc_rc" -eq 1 && -z "${_vpc_eips// /}" ]] || _vpc_result=failed
fi
          	CURRENT_VPC=$(aws ec2 describe-vpcs|grep -i VpcId|wc -l || true)
                echo ""
        	echo ""
        	echo "#############################################################################"
        	echo ""
        	echo ""
		if [[ "$_vpc_result" == ok ]]; then
        		option_picked_green "VPC ${VPC_ID} deleted !" 2>&1 |tee -a $CLUSTER_LOG
			mv "$CLUSTER_LOG" /tmp
		else
			option_picked "VPC ${VPC_ID} NOT completely deleted: check the messages above and $CLUSTER_LOG" 2>&1 |tee -a $CLUSTER_LOG
		fi
#mv *.log /tmp
#
	else
		if [ "$COUNTER" -eq "$VPC_COUNT" ]; then option_picked "That doesn't match or no VPC was chosen, returning to the Tools Menu !"
		else
		echo ""
		fi
        fi
	done
else
echo " "
echo " "
option_picked "Unfortunately there are NO VPCs in this AWS accout"
fi
#
echo ""
echo ""
ppp=x
echo "Press ENTER to go back to the Menu"
read -r ppp || true
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Tools Menu - Option 8 - Delete ALL (Clusters, VPCs)
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
Delete_ALL() {
#set -x
CHECK_GM="Delete_ALL"
local _sno_n _errexit=0
[[ $- == *e* ]] && _errexit=1
_sno_n=$(Count_Sno_Lab_Instances)
echo ""
echo "Delete EVERYTHING will attempt, in order:"
echo "  1) SNO / lab (masters, bastion, hub-n-sno-lab.env, sno.env resources)"
echo "  2) All ROSA HCP clusters listed below"
echo "  3) Remaining non-default VPCs"
echo ""
echo "  One-shot CLI (no menu): ${0##*/} delete-all --yes"
echo ""
echo "SNO/lab EC2 instances detected (master/bastion tags): ${_sno_n}"
[[ -f "${SNO_DIR}/hub-n-sno-lab.env" ]] && echo "  hub-n-sno lab file: ${SNO_DIR}/hub-n-sno-lab.env (will be torn down)"
[[ -f "${SNO_DIR}/sno.env" ]] && echo "  standalone sno.env: ${SNO_DIR}/sno.env"
if [[ "${_sno_n:-0}" -gt 0 ]] || [[ -f "${SNO_DIR}/hub-n-sno-lab.env" ]] || [[ -f "${SNO_DIR}/sno.env" ]]; then
  echo "  (ROSA count may be 0 — SNO cleanup still runs)"
fi
if [[ "${DELETE_ALL_NONINTERACTIVE:-}" != "yes" ]]; then
  printf "Delete EVERYTHING (irreversible)? [y/N] "
  read -r _del_all </dev/tty || _del_all=n
  if [[ ! "${_del_all:-}" =~ ^[Yy]$ ]]; then
    echo "Aborted."
    return 0
  fi
fi
  DELETE_EVERYTHING=yes
  export DELETE_EVERYTHING
  set +e
  delete_everything_cascade
  echo ""
  echo "Press ENTER to go back to the Menu"
  read -r _ppp </dev/tty || true
  [[ "$_errexit" -eq 1 ]] && set -e
  return 0
}

# Single cascade: SNO/lab → ROSA HCP → VPC (CF stack). Tools → 9, or: ./rosa_hcp.sh delete-all [--yes]
delete_everything_cascade() {
  local _errexit=0 _vpc_failed=0 _rosa_failed=0 _rosa_list="" _urc=0
  [[ $- == *e* ]] && _errexit=1
  set +e
  DELETE_EVERYTHING=yes
  export DELETE_EVERYTHING
  CLUSTER_LOG="${SNO_DIR}/delete-all-$(date +%y%m%d%H%M).log"
  touch "$CLUSTER_LOG"
  local _da_log="$CLUSTER_LOG"
  echo "=== delete-all cascade $(date) ===" | tee -a "$CLUSTER_LOG"
  stats_emit "delete_all" "phase=start"
  if ! Delete_All_Sno_And_Lab; then
    option_picked "Delete EVERYTHING STOPPED: SNO/lab cleanup is incomplete. ROSA clusters and VPCs were not touched, state files are kept. Fix the errors above and run it again." 2>&1 | tee -a "$CLUSTER_LOG"
    stats_workflow_result "delete_all" fail "phase=sno" || true
    unset DELETE_EVERYTHING
    [[ "$_errexit" -eq 1 ]] && set -e
    return 1
  fi
  if ! _rosa_list=$(rosa list clusters 2>> "$CLUSTER_LOG"); then
    option_picked "'rosa list clusters' FAILED: i cluster ROSA non vengono elaborati" 2>&1 | tee -a "$CLUSTER_LOG"
    _rosa_failed=$((_rosa_failed + 1))
    _rosa_list=""
  fi
  CLUSTER_LIST=$(grep -i "hosted cp" <<< "$_rosa_list" | grep -v uninstalling | awk '{print $2}' || true)
if [ -n "$CLUSTER_LIST" ]; then
   echo "Current ROSA cluster list:"
   echo "$CLUSTER_LIST"
   echo ""
   echo ""
	for a in $CLUSTER_LIST
	do
             VPC_ID=""
             CLUSTER_NAME=$a
             CLUSTER_LOG=$INSTALL_DIR/$CLUSTER_NAME.log
# Collecting a few cluster details
#
             rosa describe cluster -c "$CLUSTER_NAME" > $CLUSTER_NAME.txt
             OIDC_ID=$(cat $CLUSTER_NAME.txt |grep OIDC| awk -F/ '{print $4}'|cut -c 1-32 || true)
             DEPLOYMENT=$(cat $CLUSTER_NAME.txt |grep "Data Plane"|awk -F: '{print $2}' || true)
             DESIRED_NODES=$(cat $CLUSTER_NAME.txt |grep -i "Compute (desired)"|awk -F: '{print $2}' || true)
             CURRENT_NODES=$(cat $CLUSTER_NAME.txt |grep -i "Compute (current)"|awk -F: '{print $2}' || true)
# Find VPC_ID
             SUBN=$(cat $CLUSTER_NAME.txt |grep -i "Subnets"|awk '{print $3}'|xargs|tr ',' '\n' || true)
             VPC_ID=$(aws ec2 describe-subnets --subnet-ids $SUBN|grep -i vpc|awk -F\" '{print $4}'|xargs || true)
             PREFIX="$CLUSTER_NAME"
             echo "#" >> "$CLUSTER_LOG" 2>&1
             echo "# Start deleting ROSA cluster $CLUSTER_NAME, VPC, roles, etc. "  >> "$CLUSTER_LOG" 2>&1
             echo "# Further details can be found in $CLUSTER_LOG LOG file" >> "$CLUSTER_LOG" 2>&1
             echo "#" >> "$CLUSTER_LOG" 2>&1
             echo "############################################################################################################# "
             echo "# "
             echo "#  Picked ==> " "$CLUSTER_NAME"
             echo "#  Cluster " $a "is a " $DEPLOYMENT "deployment with "$CURRENT_NODES" of"$DESIRED_NODES "nodes in VPC "$VPC_ID
# removing the cluster 
           option_picked "#  Going to delete the ROSA cluster named " "$CLUSTER_NAME" " and the VPC " "$VPC_ID" 2>&1 |tee -a "$CLUSTER_LOG"
             echo "#  You can watch logs with \"$ tail -f $CLUSTER_LOG\"" 2>&1 |tee -a "$CLUSTER_LOG"
           _urc=0
           Rosa_Uninstall_Cluster "$CLUSTER_NAME" "$CLUSTER_LOG" || _urc=$?
           if [[ "$_urc" -ne 0 ]]; then
             if [[ "$_urc" -eq 1 ]]; then
               option_picked "rosa delete cluster ${CLUSTER_NAME} FAILED: roles, OIDC, jump host and VPC untouched. See $CLUSTER_LOG" 2>&1 |tee -a "$_da_log"
             else
               option_picked "Uninstall of ${CLUSTER_NAME} not confirmed: roles, OIDC, jump host and VPC untouched. See $CLUSTER_LOG" 2>&1 |tee -a "$_da_log"
             fi
             _rosa_failed=$((_rosa_failed + 1))
             rm -f "$CLUSTER_NAME".txt
             continue
           fi
# Removing Jump Host if any
             JUMP_HOST="$CLUSTER_NAME"-jump-host
             JUMP_HOST_ID=$(aws ec2 describe-instances --filters Name=tag:Name,Values=$JUMP_HOST Name=instance-state-name,Values=pending,running,stopping,stopped --query "Reservations[*].Instances[*].InstanceId" --output text)
             if [[ -n "$JUMP_HOST_ID" && "$JUMP_HOST_ID" != "None" ]]; then
               JUMP_HOST_KEY=$(aws ec2 describe-instances --instance-ids $JUMP_HOST_ID --query "Reservations[0].Instances[0].KeyName" --output text)
               echo "Deleting the JUMP HOST ID " "$JUMP_HOST_ID" 2>&1 |tee -a "$CLUSTER_LOG"
               aws ec2 terminate-instances --instance-ids $JUMP_HOST_ID >> "$CLUSTER_LOG" 2>&1
               if [[ -n "$JUMP_HOST_KEY" && "$JUMP_HOST_KEY" != "None" ]]; then
                 echo "Deleting the key-pair named " "$JUMP_HOST_KEY" 2>&1 |tee -a "$CLUSTER_LOG"
                 aws ec2 delete-key-pair --key-name "$JUMP_HOST_KEY" >> "$CLUSTER_LOG" 2>&1
                 [[ -f "$JUMP_HOST_KEY" ]] && mv -f "$JUMP_HOST_KEY" /tmp
               fi
             fi
             echo "#  Deleting operator-roles with PREFIX= " "$PREFIX" 2>&1 |tee -a "$CLUSTER_LOG"
# removing operator roles
           rosa delete operator-roles --prefix $PREFIX -m auto -y >> "$CLUSTER_LOG" 2>&1 || option_picked "operator-roles ${PREFIX} not deleted" 2>&1 |tee -a "$_da_log"
           if [[ -n "$OIDC_ID" ]]; then
             echo "#  Deleting OIDC " $OIDC_ID 2>&1 |tee -a "$CLUSTER_LOG"
             rosa delete oidc-provider --oidc-config-id "$OIDC_ID" -m auto -y >> "$CLUSTER_LOG" 2>&1 || option_picked "oidc-provider ${OIDC_ID} not deleted" 2>&1 |tee -a "$_da_log"
           fi
# removing account roles
             echo "#  Deleting account-roles with PREFIX= " "$PREFIX" 2>&1 |tee -a "$CLUSTER_LOG"
           rosa delete account-roles --mode auto --prefix $PREFIX --yes >> "$CLUSTER_LOG" 2>&1 || option_picked "account-roles ${PREFIX} not deleted" 2>&1 |tee -a "$_da_log"
               echo "########### " 2>&1 |tee -a "$CLUSTER_LOG"
# The VPC is handled in phase 3, once every cluster has been processed
              CURRENT_VPC=$(aws ec2 describe-vpcs|grep -i VpcId|wc -l || true)
              CURRENT_HCP=$(rosa list clusters  2>> /tmp/ciccio |grep -v "No clusters"|grep -v ID|grep -v WARN| wc -l || true)
              echo "############################################################################################################# "
              mv "$CLUSTER_LOG" /tmp
              mv "$CLUSTER_NAME".txt /tmp
#
        done
  else
   echo ""
   option_picked "No ROSA HCP clusters in this account (continuing with VPC cleanup)"
  fi
  echo ""
  CLUSTER_LOG="$_da_log"
  echo "==> Phase 3: VPC (le VPC ancora usate da un cluster ROSA vengono conservate)"
  VPC_LIST=$(aws ec2 describe-vpcs --filters Name=isDefault,Values=false \
    --query 'Vpcs[].VpcId' --output text 2>/dev/null || aws ec2 describe-vpcs | grep -i vpcid | awk '{print $2}' | tr -d '",')
  if [ -n "$VPC_LIST" ]; then
    echo "Non-default VPCs: $VPC_LIST"
    for b in $VPC_LIST; do
      VPC_ID=$b
      if Other_Clusters_In_VPC "" "$VPC_ID"; then
        option_picked "VPC ${VPC_ID} kept: a ROSA cluster still uses it (Classic, failed or still uninstalling) or it cannot be verified" 2>&1 | tee -a "$CLUSTER_LOG"
        _vpc_failed=$((_vpc_failed + 1))
        continue
      fi
      echo "Going to delete VPC --> $VPC_ID"
      if Delete_Vpc_Full "$VPC_ID"; then
        option_picked_green "VPC ${VPC_ID} deleted" 2>&1 | tee -a "$CLUSTER_LOG"
      else
        option_picked "VPC ${VPC_ID} NOT completely deleted" 2>&1 | tee -a "$CLUSTER_LOG"
        _vpc_failed=$((_vpc_failed + 1))
      fi
    done
  else
    echo "No non-default VPCs left."
  fi
  unset DELETE_EVERYTHING
  if [[ "$_vpc_failed" -gt 0 || "$_rosa_failed" -gt 0 ]]; then
    option_picked "Cascade delete finished with errors: ${_rosa_failed} ROSA step(s) failed, ${_vpc_failed} VPC(s) not deleted. Log: $CLUSTER_LOG"
    stats_workflow_result "delete_all" fail "phase=$([[ "$_rosa_failed" -gt 0 ]] && echo rosa || echo vpc)" || true
    [[ "$_errexit" -eq 1 ]] && set -e
    return 1
  fi
  option_picked_green "Cascade delete finished. Log: $CLUSTER_LOG"
  stats_workflow_result "delete_all" ok || true
  [[ "$_errexit" -eq 1 ]] && set -e
  return 0
}
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
# Various Checks (CLIs)
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
various_checks(){
#set -x
#ocm whoami &> /dev/null
#if [ $? -ne 0 ]; then
#	option_picked " You must be logged into OCM (via either ocm login or rosa login) for ROSA commands to work"
#	echo " "
#	option_picked " In order to log in it is mandatory to use '--token', '--user' and '--password', or '--client-id' and '--client-secret'.
#You can obtain a token at: https://console.redhat.com/openshift/token .
#See 'ocm login --help' for full help."
#  exit 1
#fi
if ! rosa list clusters &> /dev/null; then
        option_picked "You must be logged into OCM (via either ocm login or rosa login) for ROSA commands to work."
        option_picked "Please log in with 'rosa login --use-device-code' or 'rosa login --use-auth-code' and try again."
  exit 1
fi


##########################################################################################################################################
# Check if AWS CLI is installed
CLI_TEST=0
#
if [ "$(which aws 2>&1 > /dev/null;echo $?)" == "0" ]
        then
                echo "" > /dev/null
        else
		CLI_TEST=$((CLI_TEST=+1))
		option_picked "WARNING: AWS CLI is NOT installed ! Please use Option 9 and then Option 2 from the MENU to install only this one, or Option 9 and then Option 5 to install all CLIs needed by ROSA ."
fi
# Check if ROSA CLI is installed && rosa login
#
if [ "$(which rosa 2>&1 > /dev/null;echo $?)" == "0" ]
	then
                echo "" > /dev/null
 	else
		CLI_TEST=$((CLI_TEST=+1))
		option_picked "WARNING: ROSA CLI is NOT installed ! Please use Option 9 and then Option 3 from the MENU to install only this one, or Option 9 and then Option 5 to install all CLIs needed by ROSA ."
fi
# Check if OC CLI is installed
#
if [ "$(which oc 2>&1 > /dev/null;echo $?)" == "0" ]
	then
                echo "" > /dev/null
	else
		CLI_TEST=$((CLI_TEST=+1))
		option_picked "WARNING: OC CLI is NOT installed ! Please use Option 9 and then Option 4 from the MENU to install only this one, or Option 9 and then Option 5 to install all CLIs needed by ROSA ."
fi
# Check if JQ is installed
#
if [ "$(which jq 2>&1 > /dev/null;echo $?)" == "0" ]
	then
                echo "" > /dev/null
	else
		CLI_TEST=$((CLI_TEST=+1))
		option_picked "WARNING: JC CLI is NOT installed ! Please use Option 9 and then Option 5 from the main Menu, this will install all CLIs needed by ROSA ."
fi
#   echo " "
#   echo " "
#   echo " "
#   echo " "
#   read -p "Press ENTER to continue"
#exit 1
}
#BLOCK INSTALLATION IN CASE OF MISSING CLIs
BLOCK_INST() {
if [ $CLI_TEST = 0 ]; then 
	echo "" > /dev/null
else
   	echo " "
   	echo " "
   	option_picked "   ... sorry, you must install all missing CLIs before to proceed "
   	echo " "
   	echo " "
	exit 1
fi
}

#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
# Perform several checks at the same time 
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
Several_Checks() {
#
RED='\033[0;31m'
GREEN='\033[0;34m'
PURPLE='\033[0;35m'
LPURPLE='\033[1;35m'
BLUE='\033[0;34m'
LBLUE='\033[1;34m'
CYAN='\033[0;36m'
LCYAN='\033[1;36m'
NC='\033[0m' # No Color
echo "#"
echo "-----------------------------------------------------------------------------"
echo -e "${CYAN}I: ${NC}Fetching VPCs"
aws ec2 describe-vpcs | jq -r '.Vpcs[].VpcId' || echo "Could not list VPCs (aws or jq failed)."
echo "#"
echo "-----------------------------------------------------------------------------"
echo -e "${CYAN}I: ${NC}Fetching ROSA clusters"
rosa list clusters || echo "Could not list ROSA clusters."
echo "#"
echo "-----------------------------------------------------------------------------"
rosa list oidc-providers || echo "Could not list OIDC providers."
echo "#"
echo "-----------------------------------------------------------------------------"
rosa list ocm-role || echo "Could not list the OCM role."
echo "#"
echo "-----------------------------------------------------------------------------"
rosa list user-role || echo "Could not list the user role."
echo "#"
echo "-----------------------------------------------------------------------------"
rosa list account-role || true
echo "#"
echo "-----------------------------------------------------------------------------"
rosa list operator-roles || true
echo "#"
echo " -------------------------------- E O F  -------------------------------------"
echo " "
echo " "
echo " "
ppp=x
echo "Press ENTER to go back to the Menu"
read -r ppp || true
}
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
CHECK_BILLING_ACC() {
BILLING_ACCOUNT=0
#set -x 
CLUSTER_ERR=/tmp/out1
rosa create cluster --cluster-name=gm-cluster --sts --hosted-cp --version 2 -m auto -y &> $CLUSTER_ERR || true
IS_BILL=$(grep -E "ERR: A billing account is required" < $CLUSTER_ERR || true)
if [ -n "$IS_BILL" ]; then
        echo " "
        echo " "
        echo " "
        echo " "
        echo " Warning: Billing account not linked to organization at the aws marketplace: a billing account is required for Hosted Control Plane clusters."
        echo " Please check the script prerequisites --> https://github.com/CSA-RH/rosa-hcp-fast-deploy?tab=readme-ov-file#script-prerequisites "
        echo " or just follow the official documentation --> https://docs.openshift.com/rosa/cloud_experts_tutorials/cloud-experts-rosa-hcp-activation-and-account-linking-tutorial.html "
        echo " "
        echo " "
        echo " Thanks ! "
        echo " "
        echo " "
        BILLING_ACCOUNT=1
        Fine
else
        echo ""
fi
rm $CLUSTER_ERR
}
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
RH_OFFLINE_TOKEN() {
#set -x 
RHCS_TOKEN=x
        echo " "
        echo " "
        echo " "
        echo " "
        read -r -p "Please enter a valid offline Red Hat OpenShift Cluster Manager token: " RHCS_TOKEN
        echo " "
        echo " "
        echo " Thanks ! "
        echo " "
        echo " "
}
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
CHECK_ROSA_VERSIONS() {
#set -x
  echo "ROSA hosted control planes (stable):"
  rosa_show_recent_openshift_versions yes
  echo ""
  echo "ROSA classic (stable, excerpt):"
  rosa list versions 2>/dev/null | head -18 || true
echo " "
echo " "
sleep_5
        ppp=x
        echo "Press ENTER to go back to the Menu"
        read -r ppp
}
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
sno_openshift_image_arch() {
  local itype="${1:-${SNO_INSTANCE_TYPE:-${LAB_SNO_INSTANCE_TYPE:-r6i.xlarge}}}"
  case "$itype" in
    # Graviton = famiglie con suffisso "g" (g5g, g6g, m6g, ...). g5/g6 (GPU NVIDIA) sono x86_64.
    g5g.*|g6g.*|m6g*|m7g*|m8g*|t4g*|c6g*|c7g*|c8g*|r6g*|r7g*|r8g*|x2gd*) echo aarch64 ;;
    *) echo x86_64 ;;
  esac
}

# openshift-install/oc must match OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE (not always "stable").
sno_openshift_clients_mirror_base() {
  local ver="${1:-${OPENSHIFT_VERSION:-${CLUSTER_OPENSHIFT_VERSION:-}}}"
  if [[ -n "$ver" ]]; then
    echo "https://mirror.openshift.com/pub/openshift-v4/clients/ocp/${ver}"
  else
    echo "https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable"
  fi
}

# Elenco versioni OCM/ROSA (mai --version 2; fallback Valid = versioni più recenti, non tail su 4.14.x)
rosa_list_openshift_versions_to_file() {
  local out="$1" hosted_cp="${2:-yes}" CLUSTER_ERR
  : > "$out"
  if ! command -v rosa &>/dev/null; then
    return 1
  fi
  if [[ "$hosted_cp" == "yes" ]]; then
    rosa list versions --hosted-cp 2>/dev/null | awk 'NR>1 && $1 ~ /^[0-9]+\.[0-9]+/ {print $1}' >> "$out" || true
    # CLI senza --hosted-cp su list: prova elenco completo
    [[ ! -s "$out" ]] && rosa list versions 2>/dev/null | awk 'NR>1 && $1 ~ /^[0-9]+\.[0-9]+/ {print $1}' >> "$out" || true
  else
    rosa list versions 2>/dev/null | awk 'NR>1 && $1 ~ /^[0-9]+\.[0-9]+/ {print $1}' >> "$out" || true
  fi
  if [[ ! -s "$out" ]]; then
    CLUSTER_ERR=$(mktemp "${TMPDIR:-/tmp}/rosa-ver-err.XXXXXX")
    rosa create cluster --cluster-name=gm-version-probe --sts --hosted-cp --version 9.9.9 -m auto -y &> "$CLUSTER_ERR" || true
    grep -E 'Valid' < "$CLUSTER_ERR" | awk -F: '{print $2}' | tr ' ' '\n' \
      | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V -r | head -25 >> "$out" 2>/dev/null || true
    rm -f "$CLUSTER_ERR"
  fi
  if [[ -s "$out" ]]; then
    sort -u -V -r "$out" -o "$out"
  fi
}

rosa_show_recent_openshift_versions() {
  local hosted_cp="${1:-yes}" VER_LIST _def _line
  VER_LIST=$(mktemp "${TMPDIR:-/tmp}/rosa-ver-list.XXXXXX")
  if rosa_list_openshift_versions_to_file "$VER_LIST" "$hosted_cp"; then
    :
  fi
  if [[ -s "$VER_LIST" ]]; then
    echo "  Versioni ROSA su AWS (stable, più recenti — rosa list versions${hosted_cp:+ --hosted-cp}):"
    if [[ "$hosted_cp" == "yes" ]]; then
      _def=$(rosa list versions --hosted-cp 2>/dev/null | awk '$2 == "yes" {print $1; exit}' || true)
    else
      _def=$(rosa list versions 2>/dev/null | awk '$2 == "yes" {print $1; exit}' || true)
    fi
    [[ -n "$_def" ]] && echo "    default consigliato: ${_def}"
    head -n 15 "$VER_LIST" | while read -r _line; do
      [[ "$_line" == "$_def" ]] && echo "    ${_line}  (default)" || echo "    ${_line}"
    done
    [[ $(wc -l < "$VER_LIST" | tr -d ' ') -gt 15 ]] && echo "    ..."
  else
    echo "  (rosa list versions non disponibile — rosa login?)"
  fi
  rm -f "$VER_LIST"
}

# scope=rosa aggiorna solo il pin ROSA; scope=sno solo il pin SNO. Non si sovrascrivono.
prompt_openshift_version_optional() {
  local kind="${1:-ROSA}" hosted_cp="${2:-yes}" scope="${3:-rosa}" VER_LIST _v _arch
  VER_LIST=$(mktemp "${TMPDIR:-/tmp}/rosa-ver-list.XXXXXX")
  echo ""
  echo "OpenShift version for ${kind}: (${SCRIPT_VERSION})"
  echo "  Press ENTER = default (versione default rosa list versions)"
  if command -v rosa &>/dev/null && ! rosa whoami &>/dev/null; then
    option_picked "rosa non loggato — esegui: rosa login (altrimenti l'elenco versioni può essere incompleto)"
  fi
  if command -v rosa &>/dev/null; then
    rosa_show_recent_openshift_versions "$hosted_cp"
    rosa_list_openshift_versions_to_file "$VER_LIST" "$hosted_cp"
  else
    echo "  (rosa CLI non disponibile — inserisci X.Y.Z manualmente o ENTER per default installer)"
  fi
  read -r -p "Version [Enter=latest]: " _v </dev/tty || _v=
  _v=$(echo "$_v" | tr -d '[:space:]')
  if [[ -z "$_v" ]]; then
    _prompt_openshift_version_clear_scope "$scope"
    echo "  → latest/default (${kind})"
    rm -f "$VER_LIST"
    return 0
  fi
  if [[ -s "$VER_LIST" ]] && ! grep -qxF "$_v" "$VER_LIST" 2>/dev/null; then
    option_picked "Version '$_v' non in elenco rosa — uso comunque se formato valido"
  fi
  if [[ ! "$_v" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    option_picked "Formato versione non valido: '$_v' — uso latest"
    rm -f "$VER_LIST"
    _prompt_openshift_version_clear_scope "$scope"
    return 0
  fi
  if [[ "$scope" == sno ]]; then
    _arch=$(sno_openshift_image_arch)
    OPENSHIFT_VERSION="$_v"
    SNO_OPENSHIFT_VERSION="$_v"
    CLUSTER_OPENSHIFT_VERSION="$_v"
    SNO_RELEASE_IMAGE_OVERRIDE="quay.io/openshift-release-dev/ocp-release:${_v}-${_arch}"
    export OPENSHIFT_VERSION SNO_OPENSHIFT_VERSION CLUSTER_OPENSHIFT_VERSION SNO_RELEASE_IMAGE_OVERRIDE
    echo "  → SNO ${_v} (image arch: ${_arch})"
  else
    ROSA_OPENSHIFT_VERSION="$_v"
    ROSA_CREATE_VERSION_ARGS="--version ${_v}"
    export ROSA_OPENSHIFT_VERSION ROSA_CREATE_VERSION_ARGS
    echo "  → ROSA ${_v}"
  fi
  rm -f "$VER_LIST"
}

_prompt_openshift_version_clear_scope() {
  local scope="$1"
  if [[ "$scope" == sno ]]; then
    unset OPENSHIFT_VERSION SNO_OPENSHIFT_VERSION SNO_RELEASE_IMAGE_OVERRIDE CLUSTER_OPENSHIFT_VERSION
    export OPENSHIFT_VERSION= SNO_OPENSHIFT_VERSION= SNO_RELEASE_IMAGE_OVERRIDE= CLUSTER_OPENSHIFT_VERSION=
  else
    unset ROSA_OPENSHIFT_VERSION ROSA_CREATE_VERSION_ARGS
    export ROSA_OPENSHIFT_VERSION= ROSA_CREATE_VERSION_ARGS=
  fi
}

# LAB: hub ROSA e spoke SNO hanno ciascuna la propria versione.
prompt_lab_openshift_versions_before_install() {
  echo ""
  echo "  Versione del hub ROSA e versione degli SNO sono indipendenti."
  prompt_openshift_version_optional "ROSA HCP hub" yes rosa
  LAB_ROSA_OPENSHIFT_VERSION="${ROSA_OPENSHIFT_VERSION:-}"
  export LAB_ROSA_OPENSHIFT_VERSION
  prompt_openshift_version_optional "SNO spoke" yes sno
  LAB_OPENSHIFT_VERSION="${OPENSHIFT_VERSION:-}"
  export LAB_OPENSHIFT_VERSION
}

# ACM/MCE/ACS sul hub: worker ROSA di default m7i.xlarge. Master SNO di default r6i.xlarge (4 vCPU / 32 GiB).
prompt_lab_compute_profile_before_install() {
  local _t _s _saved
  echo ""
  echo "  Dimensionamento (ACM/MCE sul hub ROSA; ACS central spesso richiede più RAM/CPU sul management cluster):"
  echo "    ROSA worker (2× per default Single-AZ): Enter = ${DEF_MACHINE_TYPE}"
  echo "    Lab leggero (solo import spoke):       m7i.xlarge"
  echo "    Lab ACM/MCE comodo:                  m7i.2xlarge | m7i.4xlarge | r7i.2xlarge"
  read -r -p "ROSA worker instance type [Enter=${DEF_MACHINE_TYPE}]: " _t </dev/tty || _t=
  _t=$(echo "$_t" | tr -d '[:space:]')
  if [[ -n "$_t" ]]; then
    LAB_ROSA_MACHINE_TYPE="$_t"
    DEF_MACHINE_TYPE="$_t"
    export DEF_MACHINE_TYPE LAB_ROSA_MACHINE_TYPE
    echo "  → ROSA workers: $_t"
  else
    LAB_ROSA_MACHINE_TYPE="${DEF_MACHINE_TYPE}"
    export LAB_ROSA_MACHINE_TYPE
    echo "  → ROSA workers: ${DEF_MACHINE_TYPE} (default)"
  fi
  echo ""
  echo "  SNO spoke (master IPI su bastion):"
  ui_menu_option_line 1 "r6i.xlarge (default, 4 vCPU / 32 GiB)"
  ui_menu_option_line 2 "m6i.2xlarge (8 vCPU / 32 GiB)"
  ui_menu_option_line 3 "m7i.2xlarge (8 vCPU / 32 GiB)"
  ui_menu_option_line 4 "m7i.4xlarge (16 vCPU / 64 GiB)"
  ui_menu_option_line 5 "m7i.xlarge (4 vCPU / 16 GiB)"
  ui_read_menu_choice _s
  case "${_s:-1}" in
    2) LAB_SNO_INSTANCE_TYPE="m6i.2xlarge" ;;
    3) LAB_SNO_INSTANCE_TYPE="m7i.2xlarge" ;;
    4) LAB_SNO_INSTANCE_TYPE="m7i.4xlarge" ;;
    5) LAB_SNO_INSTANCE_TYPE="m7i.xlarge" ;;
    *) LAB_SNO_INSTANCE_TYPE="r6i.xlarge" ;;
  esac
  export LAB_SNO_INSTANCE_TYPE
  echo "  → SNO master: ${LAB_SNO_INSTANCE_TYPE}"
}

sno_persist_version_to_env() {
  local envf="${SNO_DIR}/sno.env" ver arch img
  [[ -f "$envf" ]] || return 0
  ver="${SNO_OPENSHIFT_VERSION:-${OPENSHIFT_VERSION:-${CLUSTER_OPENSHIFT_VERSION:-}}}"
  [[ -n "$ver" ]] || return 0
  arch="$(sno_openshift_image_arch "${SNO_INSTANCE_TYPE:-r6i.xlarge}")"
  img="${SNO_RELEASE_IMAGE_OVERRIDE:-quay.io/openshift-release-dev/ocp-release:${ver}-${arch}}"
  sed -i.bak '/^OPENSHIFT_VERSION=/d;/^SNO_RELEASE_IMAGE_OVERRIDE=/d' "$envf" 2>/dev/null
  rm -f "${envf}.bak"
  {
    echo "OPENSHIFT_VERSION=${ver}"
    echo "SNO_RELEASE_IMAGE_OVERRIDE=${img}"
  } >> "$envf"
  export OPENSHIFT_VERSION="$ver"
  export SNO_RELEASE_IMAGE_OVERRIDE="$img"
  export CLUSTER_OPENSHIFT_VERSION="$ver"
  sno_scrub_invalid_env_assignments
}

sno_apply_openshift_install_release_override() {
  local _ef="${SNO_ENV_FILE:-}"
  if [[ -n "$_ef" && -f "$_ef" ]]; then
    # shellcheck disable=SC1090
    source "$_ef" 2>/dev/null || true
  else
    [[ -f ~/sno.env ]] && sno_bastion_scrub_before_source ~/sno.env 2>/dev/null || true
    [[ -f "${SNO_DIR:-.}/sno.env" ]] && sno_safe_source_sno_env "${SNO_DIR}/sno.env" 2>/dev/null || true
  fi
  if [[ -n "${SNO_RELEASE_IMAGE_OVERRIDE:-}" ]]; then
    export OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE="$SNO_RELEASE_IMAGE_OVERRIDE"
    echo "  → openshift-install release: $OPENSHIFT_INSTALL_RELEASE_IMAGE_OVERRIDE"
    if command -v openshift-install &>/dev/null; then
      local _iv
      _iv=$(openshift-install version 2>/dev/null | head -1 || true)
      if [[ -n "${OPENSHIFT_VERSION:-}" && -n "$_iv" && "$_iv" != *"${OPENSHIFT_VERSION}"* ]]; then
        echo "  WARN: openshift-install ($_iv) may not match OPENSHIFT_VERSION=${OPENSHIFT_VERSION} — riesegui sno-bastion-install-tools"
      fi
    fi
  fi
}

PICK_ROSA_VERSION() {
#set -x 
CLUSTER_ERR=/tmp/out1
VER_LIST=/tmp/out2
rosa create cluster --cluster-name=gm-cluster --sts --hosted-cp --version 2 -m auto -y &> $CLUSTER_ERR || true
grep -E Valid < $CLUSTER_ERR |awk -F: '{print $2}'| tr ' ' '\n' | sort > $VER_LIST || true
#cat $VER_LIST
echo " "
echo " "
	ROSA_AVAIL_VERS=$(cat $VER_LIST)
	if [ -n "$ROSA_AVAIL_VERS" ]; then
   		echo "" 
                echo "Valid OpenShift versions: "
                cat $VER_LIST
                ppp2=x
                echo "Please select a valid version from the above list"
                read -r ppp2
        	for b in $ROSA_AVAIL_VERS
        	  do
                    if [ $ppp2 = $b ]; then
                    export VERS_4_TERRAFORM=$b
                    echo "Going to install ROSA version " $VERS_4_TERRAFORM
                    fi
                  done
   	else
                option_picked "It looks like you did not choose, going back to the Menu "
        fi
rm $CLUSTER_ERR $VER_LIST
}
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
# Create Jump Host for ROSA Private cluster
Create_Jump_Host() {
#set -x
# https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/finding-an-ami.html#finding-an-ami-aws-cli
# the EC2-provided parameter /aws/service/ami-amazon-linux-latest/amzn2-ami-hvm-x86_64-gp2 is available in all Regions and always points to the latest version of the Amazon Linux 2 AMI in a given Region.
#
#
#
# create a SG just for this and enable ssh
echo "Creating the SG for the Jump host and allowing SSH " 2>&1 |tee -a "$CLUSTER_LOG"
aws ec2 create-security-group --description "SG created for the ROSA cluster named ${CLUSTER_NAME}" --group-name ${CLUSTER_NAME}-SG --vpc-id ${VPC_ID_VALUE}
SG_ID=$(aws ec2 describe-security-groups --filters Name=group-name,Values=${CLUSTER_NAME}-SG | jq -r '.SecurityGroups[0].GroupId' || true)
if [[ -z "${SG_ID:-}" || "$SG_ID" == "null" || "$SG_ID" == "None" ]]; then
  echo "Jump host security group ${CLUSTER_NAME}-SG was not found. See ${CLUSTER_LOG}" | tee -a "$CLUSTER_LOG"
  return 1
fi
aws ec2 authorize-security-group-ingress --group-id "$SG_ID" --protocol tcp --port 22 --cidr 0.0.0.0/0
#
# create a key-pair just for this scope, it will be delete once done
#
echo "Creating a key-pair if any " 2>&1 |tee -a "$CLUSTER_LOG"
touch  "$CLUSTER_NAME"_KEY
aws ec2 create-key-pair \
    --key-name  "$CLUSTER_NAME"_KEY \
    --key-type rsa \
    --key-format pem \
    --query "KeyMaterial" \
    --output text >> "$CLUSTER_NAME"_KEY
chmod 400 "$CLUSTER_NAME"_KEY
#
# create the jump host
#
JUMP_HOST=${CLUSTER_NAME}-jump-host
echo "Creating the Jump host " "$JUMP_HOST" 2>&1 |tee -a "$CLUSTER_LOG"
#
aws ec2 run-instances --image-id resolve:ssm:/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 --instance-type t2.micro --region "$AWS_REGION" --subnet-id "$PUBLIC_SUB_2a" --key-name "$CLUSTER_NAME"_KEY --associate-public-ip-address --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$JUMP_HOST}]" --no-paginate --security-group-ids "$SG_ID" --count 1 >> "$CLUSTER_LOG" 2>&1
#  
#aws ec2 run-instances 
#--image-id resolve:ssm:/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
#--instance-type t2.micro \
#--region "$AWS_REGION" \
#--subnet-id "$PUBLIC_SUB_2a" \
#--key-name "$CLUSTER_NAME"_KEY \
#--associate-public-ip-address \
#--tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$JUMP_HOST}]" \
#--no-paginate \
#--security-group-ids "$SG_ID" \
#--count 1
#
ROSA_DNS=$(rosa describe cluster -c $CLUSTER_NAME|grep -i dns| awk -F: '{print $2}'| xargs || true)
# Wait for instance to be in running state before querying public IP
echo "Waiting for Jump Host to be running..." 2>&1 |tee -a "$CLUSTER_LOG"
JH_INSTANCE_ID=$(aws ec2 describe-instances --filters Name=tag:Name,Values=$JUMP_HOST --query "Reservations[0].Instances[0].InstanceId" --output text)
aws ec2 wait instance-running --instance-ids "$JH_INSTANCE_ID"
JH_PUB_IP=$(aws ec2 describe-instances --instance-ids "$JH_INSTANCE_ID" --query "Reservations[0].Instances[0].PublicIpAddress" --output text)
echo "Jump Host public IP is " "$JH_PUB_IP" 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
clear
echo "#"
echo "#########################################################################################################################################"
echo " "
echo "A few notes more: "
#
echo " "
echo  "
1) Update your /etc/hosts like following:
127.0.0.1 api.$ROSA_DNS
127.0.0.1 console-openshift-console.apps.rosa.$ROSA_DNS
127.0.0.1 oauth.$ROSA_DNS

NOTE (Mac): oc/curl must use ports 6443, 8443, 8080 instead of standard 443/80.
Example: oc login https://api.$ROSA_DNS:6443
         open https://console-openshift-console.apps.rosa.$ROSA_DNS:8443
" 2>&1 |tee -a "$CLUSTER_LOG"
#
echo " "
echo " 2) login to your newly created Jump Host: " 2>&1 |tee -a "$CLUSTER_LOG"
echo  " "
# Mac-compatible SSH tunnel: use high local ports to avoid sudo/SIP restrictions
option_picked_green "ssh -i \"${CLUSTER_NAME}_KEY\" -L 6443:api.$ROSA_DNS:6443 -L 8443:console-openshift-console.apps.rosa.$ROSA_DNS:443 -L 8080:console-openshift-console.apps.rosa.$ROSA_DNS:80 ec2-user@$JH_PUB_IP" 2>&1 |tee -a "$CLUSTER_LOG"
echo " " 2>&1 |tee -a "$CLUSTER_LOG"
echo "NOTE (Mac): using local ports 8443->443 and 8080->80 to avoid root requirement." 2>&1 |tee -a "$CLUSTER_LOG"
#
echo  " "
echo "3) from the Jump Host, download and install the OC CLI " 2>&1 |tee -a "$CLUSTER_LOG"
echo  " "
option_picked_green "
wget https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable/openshift-client-linux.tar.gz
gunzip openshift-client-linux.tar.gz
tar -xvf openshift-client-linux.tar
sudo mv oc /usr/local/bin
" 2>&1 |tee -a "$CLUSTER_LOG"
HOW_TO_LOG=$(grep "oc login" "$CLUSTER_LOG" |grep -v example || true)
echo  " "
echo " 4) login to your Public ROSA cluster " 2>&1 |tee -a "$CLUSTER_LOG"
echo  " "
option_picked_green $HOW_TO_LOG 2>&1 |tee -a "$CLUSTER_LOG"
echo  " "
}
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#//////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
#
Errore() {
    option_picked "Wrong option: pick an option from the menu";
    clear
}
#
Require_Oidc_Id() {
  OIDC_ID=$(rosa create oidc-config --mode auto --managed --yes -o json | jq -r '.id' || true)
  if [[ -z "${OIDC_ID:-}" || "$OIDC_ID" == "null" ]]; then
    echo "OIDC config was not created. Cleaning up roles and VPC." | tee -a "$CLUSTER_LOG"
    OPSIDIDITAGAIN_REM_INST
  fi
}
OPSIDIDITAGAIN_REM_INST(){
  local registered=0 sn left="" region="${AWS_REGION:-$(aws configure get region 2>/dev/null || true)}"
  echo " "
  printf "${fgred:-} ... Ops! ${normal:-}"
  printf "${fgred:-} Something went wrong: please read the documentation and check the log file for any other messages. ${normal:-}"
  echo " "
  # A cluster that ROSA knows about needs its roles, OIDC and network: touch nothing
  Rosa_Cluster_Registered "$CLUSTER_NAME" || registered=$?
  if [[ "$registered" -ne 1 ]]; then
    if [[ "$registered" -eq 0 ]]; then
      option_picked "Il cluster ${CLUSTER_NAME} risulta registrato in ROSA: ruoli, OIDC e rete NON vengono rimossi." 2>&1 | tee -a "$CLUSTER_LOG"
      echo "Per rimuoverlo: Tools -> 6 (log: $CLUSTER_LOG)" | tee -a "$CLUSTER_LOG"
    else
      option_picked "Impossibile verificare se ${CLUSTER_NAME} esiste ('rosa list clusters' fallito): ruoli, OIDC e rete NON vengono rimossi." 2>&1 | tee -a "$CLUSTER_LOG"
    fi
    stats_rosa_install_fail_abort
    exit 1
  fi
  rosa delete operator-roles --prefix $PREFIX -m auto -y >> "$CLUSTER_LOG" 2>&1 || true
  rosa delete account-roles --prefix $PREFIX -m auto -y >> "$CLUSTER_LOG" 2>&1 || true
  if [[ -n "${OIDC_ID:-}" && "$OIDC_ID" != "null" ]]; then
    rosa delete oidc-provider --oidc-config-id "$OIDC_ID" -m auto -y >> "$CLUSTER_LOG" 2>&1 || true
  fi
  VPC_ID="${VPC_ID_VALUE:-}"
  echo "#############################################################################"
  if ! is_aws_id vpc "$VPC_ID"; then
    option_picked "VPC non identificata: nessuna risorsa di rete rimossa" 2>&1 | tee -a "$CLUSTER_LOG"
  elif [[ "${VPC_REUSED:-}" == "yes" ]]; then
    # Reused VPC: only the two subnets created by this install are ours
    option_picked "VPC ${VPC_ID} riusata: rimuovo solo le subnet create per ${CLUSTER_NAME}, il resto non viene toccato" 2>&1 | tee -a "$CLUSTER_LOG"
    Delete_Cluster_Subnets "$VPC_ID" yes ${PUBLIC_SUB_2a:-} ${PRIV_SUB_2a:-} || true
    for sn in ${PUBLIC_SUB_2a:-} ${PRIV_SUB_2a:-}; do
      AWS_REGION="$region" _sno_gone subnet "$sn" || left="$left $sn"
    done
    if [[ -n "$left" ]]; then
      option_picked "Subnet non rimosse:${left}" 2>&1 | tee -a "$CLUSTER_LOG"
    else
      option_picked_green "Subnet di ${CLUSTER_NAME} rimosse" 2>&1 | tee -a "$CLUSTER_LOG"
    fi
  elif [[ "${VPC_REUSED:-}" != "no" ]]; then
    option_picked "Non risulta che la VPC ${VPC_ID} sia stata creata da questa installazione: conservata" 2>&1 | tee -a "$CLUSTER_LOG"
  elif Vpc_Is_In_Use "$CLUSTER_NAME" "$VPC_ID"; then
    option_picked "VPC ${VPC_ID} in uso (o non verificabile): conservata" 2>&1 | tee -a "$CLUSTER_LOG"
  else
    echo "Start deleting VPC ${VPC_ID}" 2>&1 | tee -a "$CLUSTER_LOG"
    if Delete_Vpc_Full "$VPC_ID"; then
      option_picked_green "VPC ${VPC_ID} deleted !" 2>&1 | tee -a "$CLUSTER_LOG"
    else
      option_picked "VPC ${VPC_ID} NOT completely deleted: retry with Tools -> 7" 2>&1 | tee -a "$CLUSTER_LOG"
    fi
  fi
  echo " "
  stats_rosa_install_fail_abort
  exit 1
}
#
option_picked_green(){
    msgcolor=$(echo "\033[1;32m") # bold green
###    msgcolor=$(echo "\033[102m") # bold green
    normal=$(echo "\033[00;00m") # normal white
    message=${@:-"${normal}Error: No message passed"}
    printf "${msgcolor}${message}${normal}\n"
}
#
option_picked(){
    msgcolor=$(echo "\033[01;31m") # bold red
    normal=$(echo "\033[00;00m") # normal white
    message=${@:-"${normal}Error: No message passed"}
    printf "${msgcolor}${message}${normal}\n"
}

# --- Interactive UI (menu a tasto singolo / conferme — sempre /dev/tty) ---
ui_menu_init_colors() {
  UI_NORM=$(echo "\033[m")
  UI_CYAN=$(echo "\033[36m")
  UI_YELL=$(echo "\033[33m")
  UI_RED=$(echo "\033[31m")
}

ui_menu_prompt_one_key() {
  # $1 empty: prompt standard; altrimenti testo (senza newline finale)
  local _pfx="${1:-}"
  ui_menu_init_colors
  if [[ -z "$_pfx" ]]; then
    printf "\nPremi ${UI_YELL}opzione${UI_NORM} (un tasto) o ${UI_RED}x${UI_NORM} annulla: "
  else
    printf "%b" "$_pfx"
  fi
}

# Milestone in log file (deploy unattended / tail sno-unattended-deploy.log)
sno_log_step() {
  printf '==> %s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

ui_read_menu_choice() {
  # ui_read_menu_choice OUTVAR_NAME [prompt_prefix optional]
  # nameref: sicuro con set -u anche se OUTVAR_NAME è _c / _s / choice
  local -n _ui_menu_pick_ref="$1"
  local _key=""
  ui_menu_prompt_one_key "${2:-}"
  read -r -s -n 1 _key </dev/tty || _key=
  echo ""
  _ui_menu_pick_ref="$_key"
}

# Regression set -u: ./rosa_hcp.sh selftest-ui
_rosa_ui_nameref_smoke() {
  local -n _ref="$1"
  _ref="z"
}
rosa_hcp_selftest_ui() {
  set -euo pipefail
  local _c _s choice sub_tools
  _rosa_ui_nameref_smoke _c
  [[ "$_c" == z ]] || { echo "selftest-ui FAIL: _c"; return 1; }
  _rosa_ui_nameref_smoke _s
  [[ "$_s" == z ]] || { echo "selftest-ui FAIL: _s"; return 1; }
  _rosa_ui_nameref_smoke choice
  [[ "$choice" == z ]] || { echo "selftest-ui FAIL: choice"; return 1; }
  _rosa_ui_nameref_smoke sub_tools
  [[ "$sub_tools" == z ]] || { echo "selftest-ui FAIL: sub_tools"; return 1; }
  echo "selftest-ui OK"
  return 0
}

ui_confirm_yes_no() {
  local _q="$1" _y
  if [[ -n "$_q" ]]; then
    printf "%s" "$_q"
  else
    printf "[y/N] "
  fi
  read -r _y </dev/tty || _y=n
  [[ "${_y:-}" =~ ^[Yy]$ ]]
}

ui_press_enter() {
  read -r -p "${1:-Press Enter...}" _ </dev/tty || true
}

ui_menu_option_line() {
  local _n="$1" _t="$2"
  ui_menu_init_colors
  printf "${UI_CYAN}** ${UI_YELL}%s${UI_CYAN}) %s${UI_NORM}\n" "$_n" "$_t"
}

ui_menu_invalid_choice() {
  option_picked "Scelta non valida — usa le voci nel menu o x"
}

sleep_5() {
 hour=0
 min=0
 sec=5
        while [ $hour -ge 0 ]; do
                 while [ $min -ge 0 ]; do
                         while [ $sec -ge 0 ]; do
                                 echo -ne "$hour:$min:$sec\033[0K\r"
                                 sec=$((sec - 1))
                                 sleep 1
                         done
                         sec=59
                         min=$((min - 1))
                 done
                 min=59
                 hour=$((hour - 1))
         done
}
sleep_10() {
 hour=0
 min=0
 sec=10
        while [ $hour -ge 0 ]; do
                 while [ $min -ge 0 ]; do
                         while [ $sec -ge 0 ]; do
                                 echo -ne "$hour:$min:$sec\033[0K\r"
                                 sec=$((sec - 1))
                                 sleep 1
                         done
                         sec=59
                         min=$((min - 1))
                 done
                 min=59
                 hour=$((hour - 1))
         done
}
sleep_120() {
 hour=0
 min=2
 sec=0
        while [ $hour -ge 0 ]; do
                 while [ $min -ge 0 ]; do
                         while [ $sec -ge 0 ]; do
                                 echo -ne "$hour:$min:$sec\033[0K\r"
                                 sec=$((sec - 1))
                                 sleep 1
                         done
                         sec=59
                         min=$((min - 1))
                 done
                 min=59
                 hour=$((hour - 1))
         done
}
#
sleep_180() {       
 hour=0          
 min=3  
 sec=0          
        while [ $hour -ge 0 ]; do 
                 while [ $min -ge 0 ]; do
                         while [ $sec -ge 0 ]; do
                                 echo -ne "$hour:$min:$sec\033[0K\r"
                                 sec=$((sec - 1))
                                 sleep 1
                         done
                         sec=59
                         min=$((min - 1))
                 done
                 min=59
                 hour=$((hour - 1))
         done
}
#
Countdown() {
    sec=5
    while [ $sec -gt 0 ]; do
        echo -ne "Returning to menu in $sec\033[0K\r"
        sleep 1
        ((sec--))
    done
    echo ""  # Vai a capo alla fine
}

#
Countdown_20() {
 hour=0
 min=0
 sec=20
        while [ $hour -ge 0 ]; do
                 while [ $min -ge 0 ]; do
                         while [ $sec -ge 0 ]; do
                                 echo -ne "$hour:$min:$sec\033[0K\r"
                                 sec=$((sec - 1))
                                 sleep 1
                         done
                         sec=59
                         min=$((min - 1))
                 done
                 min=59
                 hour=$((hour - 1))
         done
}
#
Fine() {
    echo " "
    echo "Thanks for using this script. Feedback is greatly appreciated, if you want you can leave yours by sending an email to gmollo@redhat.com"
    exit 0
}
# __SNO_MERGED_START__
# Embedded SNO on AWS (merged from SNO-SingleNodeOpenShift/new)


# --- SNO helpers (merged from menu.sh) ---
# P23: segreti (pull-secret, sno.env*) leggibili solo dall'utente
sno_chmod_secrets() {
  local _f
  for _f in "${SNO_DIR}/pull-secret.json" "${SNO_DIR}/sno.env" "${SNO_DIR}"/sno.env.*; do
    [[ -f "$_f" ]] && chmod 600 "$_f" 2>/dev/null || true
  done
  return 0
}

sno_resolve_path() {
  local p="${1:-}"
  case "$p" in
    "") echo "" ;;
    "~") echo "$HOME" ;;
    "~/"*) echo "$HOME/${p#~/}" ;;
    *) echo "$p" ;;
  esac
}

sno_success_message() { echo -e "[32mSUCCESS: $1[m"; }
sno_error_exit() { echo -e "[31mERROR: $1[m"; exit 1; }

sno_install_openshift_install_local() {
  local VAR1 URL BASE
  BASE=$(sno_openshift_clients_mirror_base)
  case "$OS" in
    Darwin)
      case "$ARC" in arm64) URL="${BASE}/openshift-install-mac-arm64.tar.gz" ;;
      *) URL="${BASE}/openshift-install-mac.tar.gz" ;; esac ;;
    *)
      case "$ARC" in aarch64|arm64) URL="${BASE}/openshift-install-linux-arm64.tar.gz" ;;
      *) URL="${BASE}/openshift-install-linux.tar.gz" ;; esac ;;
  esac
  [[ -n "${CLUSTER_OPENSHIFT_VERSION:-}" ]] && echo "  → openshift-install from mirror ocp/${CLUSTER_OPENSHIFT_VERSION}"
  curl -fL "$URL" -o /tmp/openshift-install.tar.gz
  tar xzf /tmp/openshift-install.tar.gz -C /tmp/
  sudo mv /tmp/openshift-install /usr/local/bin/ 2>/dev/null || mv /tmp/openshift-install "$HOME/bin/" 2>/dev/null || true
  rm -f /tmp/openshift-install.tar.gz
}

sno_check_prerequisites() {
  echo "Checking SNO prerequisites..."
  if ! command -v aws &>/dev/null; then
    option_picked "AWS CLI missing — use TOOLS menu (8) option 1 or SNO menu 1 after installing AWS CLI"
    return 1
  fi
  if ! aws sts get-caller-identity &>/dev/null; then
    option_picked "AWS credentials not configured. Run 'aws configure'."
    return 1
  fi
  if ! command -v jq &>/dev/null; then
    option_picked "jq missing — install via TOOLS menu or brew install jq"
    return 1
  fi
  if [[ ! -f "${SNO_DIR}/pull-secret.json" ]]; then
    option_picked "Missing ${SNO_DIR}/pull-secret.json — https://console.redhat.com/openshift/install/pull-secret"
    return 1
  fi
  sno_chmod_secrets
  sno_success_message "SNO prerequisites OK"
  return 0
}

# Main menu summary (under VPC + ROSA counts). Missing sno.env details stay in sno_show_status (menu 7).
sno_home_rule() {
  printf "\033[36m**************************************************************\033[m\n"
}

sno_show_status_dashboard() {
  local c _aws aws_region base_domain bkn bastion_ip _first=yes
  local -a _disp=()
  if [[ ! -f "${SNO_DIR}/sno.env" ]]; then
    echo "Current SNO: 0"
    return 0
  fi
  sno_scrub_invalid_env_assignments
  # shellcheck disable=SC1091
  sno_safe_source_sno_env 2>/dev/null || true
  while IFS= read -r c; do
    [[ -n "$c" ]] && _disp+=("$c")
  done < <(sno_cluster_names_for_display)
  if [[ ${#_disp[@]} -eq 0 && -n "${CLUSTER_NAME:-}" ]]; then
    _disp=("${CLUSTER_NAME}")
  fi
  if [[ ${#_disp[@]} -eq 0 ]]; then
    echo "Current SNO: 0"
    return 0
  fi
  aws_region=$(grep "^AWS_REGION=" "${SNO_DIR}/sno.env" | tail -1 | cut -d= -f2- || true)
  base_domain="${BASE_DOMAIN:-sno.internal}"
  bastion_ip=$(grep "^BASTION_PUBLIC_IP=" "${SNO_DIR}/sno.env" | tail -1 | cut -d= -f2- || true)
  bkn=$(grep "^BASTION_KEY_NAME=" "${SNO_DIR}/sno.env" | tail -1 | cut -d= -f2- || true)
  [[ -n "$bkn" ]] || bkn="$(sno_bastion_key_name)"
  sno_home_rule
  if [[ -n "$bastion_ip" ]]; then
    echo "Bastion access: ssh -i ${SNO_DIR}/${bkn}.pem ec2-user@${bastion_ip}"
  fi
  sno_home_rule
  echo "Current SNO: ${#_disp[@]}"
  echo "SNO Clusters:"
  for c in "${_disp[@]}"; do
    [[ "$_first" == yes ]] || echo "***"
    _first=no
    _aws=$(sno_aws_master_summary "$c" "$aws_region")
    if [[ -f "${SNO_DIR}/${c}/auth/kubeconfig" ]]; then
      if sno_cluster_ready_flag "$c" 2>/dev/null; then
        echo -e "  \033[32m✓ ${c}\033[m SNO_READY + laptop kubeconfig  (${_aws})"
      else
        echo -e "  \033[33m~ ${c}\033[m kubeconfig laptop (verificare SNO_READY)  (${_aws})"
      fi
    elif [[ "$_aws" != "no-master" ]]; then
      echo -e "    ○ ${c} master in AWS, kubeconfig non sul laptop  (${_aws})"
    else
      echo "    ○ ${c} non deployato / master assente  (${_aws})"
    fi
    echo "      API ${c}: https://api.${c}.${base_domain}:6443"
    if [[ "${SNO_PUBLISH:-}" == External ]]; then
      echo "      Ingress pubblico (default): https://console-openshift-console.apps.${c}.${base_domain}"
    fi
    if [[ "${SNO_PUBLIC_INGRESS:-no}" == yes && -n "${SNO_PUBLIC_INGRESS_DOMAIN:-}" ]]; then
      echo "      Secondo ingress: https://<app>.apps.${c}.${SNO_PUBLIC_INGRESS_DOMAIN}"
    fi
    echo "      export KUBECONFIG=~/${c}/auth/kubeconfig && oc get nodes"
  done
}

# master EC2 per cluster (stato reale AWS; non fidarsi solo di SNO_READY_*)
sno_aws_master_summary() {
  local cname="$1" region="${2:-${AWS_REGION:-us-east-2}}" mids st
  [[ -n "$cname" ]] || return 0
  mids=$(aws ec2 describe-instances --region "$region" \
    --filters "Name=tag:Name,Values=${cname}*master-0" \
              "Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down,terminated" \
    --query 'Reservations[].Instances[] | sort_by(@, &LaunchTime) | [-1].{Id:InstanceId,State:State.Name}' \
    --output text 2>/dev/null || true)
  if [[ -z "$mids" || "$mids" == "None" || "$mids" == "None	None" ]]; then
    echo "no-master"
    return 0
  fi
  echo "$mids" | awk '{printf "%s master:%s", ($2=="running"?"\033[32m✓\033[m":"\033[31m○\033[m"), $0}'
}

sno_show_status() {
  if [[ -f "${SNO_DIR}/sno.env" ]]; then
    local cluster_name aws_region vpc_id bastion_id bastion_ip bkn ready c _aws _batch_n
    local -a _disp=()
    sno_scrub_invalid_env_assignments
    # shellcheck disable=SC1091
    sno_safe_source_sno_env 2>/dev/null || true
    cluster_name="${CLUSTER_NAME:-}"
    cluster_name=$(grep "^CLUSTER_NAME=" "${SNO_DIR}/sno.env" | tail -1 | cut -d= -f2- || true)
    aws_region=$(grep "^AWS_REGION=" "${SNO_DIR}/sno.env" | tail -1 | cut -d= -f2- || true)
    vpc_id=$(grep "^VPC_ID=" "${SNO_DIR}/sno.env" | tail -1 | cut -d= -f2- || true)
    bastion_id=$(grep "^BASTION_INSTANCE_ID=" "${SNO_DIR}/sno.env" | tail -1 | cut -d= -f2- || true)
    bastion_ip=$(grep "^BASTION_PUBLIC_IP=" "${SNO_DIR}/sno.env" | tail -1 | cut -d= -f2- || true)
    bkn=$(grep "^BASTION_KEY_NAME=" "${SNO_DIR}/sno.env" | tail -1 | cut -d= -f2- || true)
    ready=$(grep "^SNO_READY_CLUSTERS=" "${SNO_DIR}/sno.env" | tail -1 | cut -d= -f2- || true)
    _batch_n=$(sno_inferred_batch_count)
    while IFS= read -r c; do
      [[ -n "$c" ]] && _disp+=("$c")
    done < <(sno_cluster_names_for_display)
    echo -e "[32mSNO state: sno.env found[m"
    printf "  Active slot: %-18s Region: %s  VPC: %s\n" "${cluster_name:-n/a}" "${aws_region:-n/a}" "${vpc_id:-none}"
    [[ "$_batch_n" -gt 1 ]] && printf "  Batch:       %s cluster(s) (menu 7→5 per tutti)\n" "$_batch_n"
    [[ -n "$bastion_id" ]] && printf "  Bastion: %s  IP: %s\n" "$bastion_id" "${bastion_ip:-n/a}"
    [[ -n "$bkn" ]] && printf "  SSH key: %s.pem\n" "$bkn"
    [[ -n "$ready" ]] && printf "  Ready:     %s\n" "$ready"
    if [[ ${#_disp[@]} -eq 0 ]]; then
      [[ -n "$cluster_name" ]] && _disp=("$cluster_name")
    fi
    for c in "${_disp[@]}"; do
      _aws=$(sno_aws_master_summary "$c" "$aws_region")
      if [[ -f "${SNO_DIR}/${c}/auth/kubeconfig" ]]; then
        if sno_cluster_ready_flag "$c" 2>/dev/null; then
          echo -e "  [32m✓ ${c}[m SNO_READY + laptop kubeconfig  (${_aws})"
        else
          echo -e "  [33m~ ${c}[m kubeconfig laptop (verificare SNO_READY)  (${_aws})"
        fi
      elif [[ "$_aws" != "no-master" ]]; then
        echo -e "    ○ ${c} master in AWS, kubeconfig non sul laptop  (${_aws})"
      else
        echo "    ○ ${c} non deployato / master assente  (${_aws})"
      fi
    done
    if [[ ${#_disp[@]} -eq 0 ]]; then
      echo "  Deploy: menu 7→3 (batch) o 4 (slot in sno.env)"
    fi
  else
    echo -e "\033[31mSNO: sno.env not found\033[m"
    echo "  Expected: ${SNO_DIR}/sno.env"
    echo "  Create it: ROSA menu 7 → SNO option 2 (network)"
  fi
}

sno_require_env() {
  if [[ ! -f "${SNO_DIR}/sno.env" ]]; then
    option_picked "Missing ${SNO_DIR}/sno.env"
    echo "  Complete SNO option 2 first (new VPC or adopt ROSA VPC), then option 3."
    return 1
  fi
  sno_scrub_invalid_env_assignments
  return 0
}

sno_bastion_key_name() {
  echo "${BASTION_KEY_NAME:-${CLUSTER_NAME:-}-bastion}"
}

sno_bastion_pem_path() {
  # shellcheck disable=SC1091
  [[ -f "${SNO_DIR}/sno.env" ]] && sno_safe_source_sno_env 2>/dev/null || true
  echo "${SNO_DIR}/$(sno_bastion_key_name).pem"
}

sno_require_bastion_key() {
  local k
  k=$(sno_bastion_pem_path)
  [[ -f "$k" ]] || {
    option_picked "Bastion key missing: $k (KEY_NAME in sno.env = BASTION_KEY_NAME)"
    return 1
  }
  return 0
}

sno_ensure_bastion_ready_if_exists() {
  sno_safe_source_sno_env
  [[ -n "${BASTION_INSTANCE_ID:-}" ]] || return 0
  sno_ensure_bastion_ready
}

sno_bastion_instance_usable() {
  local iid="$1" region="${AWS_REGION:-us-east-2}" st
  [[ -n "$iid" && "$iid" != "None" ]] || return 1
  st=$(aws ec2 describe-instances --instance-ids "$iid" --region "$region" \
    --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null || echo none)
  [[ "$st" == "running" || "$st" == "pending" || "$st" == "stopped" ]]
}

# Tutti i cluster noti (ready, slot attivo, sno.env.<name>) — menu 7→5, status
sno_cluster_names_for_display() {
  sno_safe_source_sno_env
  declare -A _seen=()
  local -a names=() c _f
  while IFS= read -r c; do
    [[ -n "$c" ]] || continue
    [[ -n "${_seen[$c]:-}" ]] && continue
    _seen[$c]=1
    names+=("$c")
  done < <(sno_cluster_names_for_cleanup 2>/dev/null || true)
  for _f in "${SNO_DIR}"/sno.env.gm-sno-*; do
    [[ -f "$_f" ]] || continue
    c="${_f#${SNO_DIR}/sno.env.}"
    [[ -n "${_seen[$c]:-}" ]] && continue
    _seen[$c]=1
    names+=("$c")
  done
  for _f in "${SNO_DIR}"/sno.env.*; do
    [[ -f "$_f" ]] || continue
    [[ "$_f" == *._batch_base ]] && continue
    case "$_f" in
      */sno.env.gm-sno-*) continue ;;
    esac
    c="${_f#${SNO_DIR}/sno.env.}"
    [[ "$c" == *.* ]] && continue
    [[ -n "${_seen[$c]:-}" ]] && continue
    _seen[$c]=1
    names+=("$c")
  done
  if [[ ${#names[@]} -eq 0 ]]; then
    [[ -n "${CLUSTER_NAME:-}" ]] && echo "$CLUSTER_NAME"
    return 0
  fi
  printf '%s\n' "${names[@]}" | LC_ALL=C sort -u
}

# Batch size reale (file sno.env.<cluster> / _batch_base), non il valore temporaneo di un redeploy singolo
sno_inferred_batch_count() {
  local n=0 _f _b
  for _f in "${SNO_DIR}"/sno.env.gm-sno-*; do
    [[ -f "$_f" ]] && n=$((n + 1))
  done
  if [[ -f "${SNO_DIR}/sno.env._batch_base" ]]; then
    _b=$(grep "^SNO_DEPLOY_COUNT=" "${SNO_DIR}/sno.env._batch_base" 2>/dev/null | tail -1 | cut -d= -f2- || true)
    [[ -n "$_b" && "$_b" =~ ^[0-9]+$ && "$_b" -gt "$n" ]] && n="$_b"
  fi
  if [[ "$n" -lt 1 ]]; then
    sno_safe_source_sno_env 2>/dev/null || true
    n="${SNO_DEPLOY_COUNT:-1}"
  fi
  echo "$n"
}

# Nomi cluster da distruggere in cleanup/full (SNO_READY_CLUSTERS + slot attivo)
sno_cluster_names_for_cleanup() {
  sno_safe_source_sno_env
  local -a names=() c seen=0
  local ready="${SNO_READY_CLUSTERS:-}"
  if [[ -n "$ready" ]]; then
    IFS=',' read -r -a names <<< "$ready"
  fi
  if [[ -n "${CLUSTER_NAME:-}" ]]; then
    for c in "${names[@]}"; do [[ "$c" == "$CLUSTER_NAME" ]] && seen=1; done
    [[ $seen -eq 0 ]] && names+=("${CLUSTER_NAME}")
  fi
  if [[ ${#names[@]} -eq 0 ]]; then
    [[ -n "${CLUSTER_NAME:-}" ]] && echo "$CLUSTER_NAME"
    return 0
  fi
  printf '%s\n' "${names[@]}"
}

# Scelta cluster (come LAB cleanup spoke): lista Ready + slot attivo
sno_prompt_pick_cluster() {
  local hint="${1:-operazione}"
  sno_safe_source_sno_env
  local -a names=() c i _n _pick _def=1
  while read -r c; do
    [[ -n "$c" ]] && names+=("$c")
  done < <(sno_cluster_names_for_cleanup)
  if [[ ${#names[@]} -eq 0 ]]; then
    option_picked "Nessun cluster in sno.env (CLUSTER_NAME / SNO_READY_CLUSTERS)" >&2
    return 1
  fi
  if [[ ${#names[@]} -eq 1 ]]; then
    echo "  → ${names[0]} (${hint})" >&2
    echo "${names[0]}"
    return 0
  fi
  echo "" >&2
  echo "Scegli cluster per ${hint}:" >&2
  for i in "${!names[@]}"; do
    local _tag=""
    [[ "${names[$i]}" == "${CLUSTER_NAME:-}" ]] && _tag=" [active slot in sno.env]"
    printf "  %s) %s%s\n" "$((i + 1))" "${names[$i]}" "$_tag" >&2
  done
  for i in "${!names[@]}"; do
    [[ "${names[$i]}" == "${CLUSTER_NAME:-}" ]] && _def=$((i + 1))
  done
  read -r -p "Scelta [1-${#names[@]}] (Enter=${_def}): " _n </dev/tty || _n=
  _n=$(echo "${_n:-$_def}" | tr -d '[:space:]')
  if ! [[ "$_n" =~ ^[0-9]+$ ]] || (( _n < 1 || _n > ${#names[@]} )); then
    option_picked "Scelta non valida" >&2
    return 1
  fi
  echo "${names[$((_n - 1))]}"
}

sno_destroy_cluster_install_dir() {
  local cname="${1:-}"
  [[ -n "$cname" ]] || return 0
  if [[ ! "$cname" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    echo "  ✗ nome cluster non valido: '${cname}' — destroy annullato (nulla rimosso)" >&2
    return 1
  fi
  local dir="${SNO_DIR}/${cname}" _rc=0 _bastion_had_dir=no _so dest k _keep="${2:-}"
  SNO_LAST_DESTROY_RAN=no   # yes solo se openshift-install destroy è stato eseguito con successo
  sno_safe_source_sno_env 2>/dev/null || true
  echo "==> Destroy OpenShift: ${cname} (attendi: openshift-install su bastion e/o laptop)"
  local _bastion_gone=no _live
  if [[ -n "${BASTION_INSTANCE_ID:-}" ]] && _sno_gone instance "$BASTION_INSTANCE_ID"; then
    # Bastion già eliminato (es. dal teardown del lab): si prosegue solo se del cluster non resta nessuna istanza
    if [[ ! -f "${dir}/metadata.json" ]]; then
      if ! _live=$(aws ec2 describe-instances --region "${AWS_REGION:-}" \
          --filters "Name=tag:Name,Values=${cname}-?????-master-*,${cname}-?????-bootstrap*" \
                    "Name=instance-state-name,Values=pending,running,stopping,stopped" \
          --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null); then
        echo "  ✗ bastion assente e istanze di ${cname} non verificabili — stato conservato" >&2
        return 1
      fi
      if [[ -n "${_live//[[:space:]]/}" && "$_live" != "None" ]]; then
        echo "  ✗ bastion assente, nessun metadata.json e istanze ancora attive (${_live}): destroy impossibile, stato conservato" >&2
        return 1
      fi
    fi
    echo "  → bastion ${BASTION_INSTANCE_ID} già eliminato"
    _bastion_gone=yes
  fi
  if [[ "$_bastion_gone" != yes && ( -n "${BASTION_INSTANCE_ID:-}" || -n "${BASTION_PUBLIC_IP:-}" ) ]]; then
    k="${SNO_DIR}/$(sno_bastion_key_name).pem"
    if [[ ! -f "$k" ]]; then
      echo "  ✗ bastion key assente: ${k} — destroy NON eseguito, stato conservato" >&2
      return 1
    fi
    if [[ -n "${BASTION_INSTANCE_ID:-}" ]]; then
      if ! sno_ensure_bastion_ready; then
        echo "  ✗ bastion non raggiungibile/avviabile — destroy NON eseguito, stato conservato" >&2
        return 1
      fi
      sno_safe_source_sno_env 2>/dev/null || true
    fi
    _so=$(sno_bastion_ssh_opts)
    dest="ec2-user@${BASTION_PUBLIC_IP}"
    ssh $_so "$dest" "test -d ~/${cname}" || _rc=$?
    case "$_rc" in
      0)
        _bastion_had_dir=yes
        _rc=0
        # [o] evita che pgrep trovi la shell remota che contiene il pattern
        ssh $_so "$dest" "pgrep -f '[o]penshift-install .*[ =/]${cname}( |\$)' >/dev/null" || _rc=$?
        if [[ "$_rc" -eq 0 ]]; then
          echo "  ✗ openshift-install in corso sul bastion per ${cname} — destroy rifiutato, stato conservato" >&2
          return 1
        elif [[ "$_rc" -ne 1 ]]; then
          echo "  ✗ verifica install in corso fallita (ssh rc=${_rc}) — destroy NON eseguito, stato conservato" >&2
          return 1
        fi
        echo "  → destroy su bastion: ~/${cname}"
        if ! ssh $_so "$dest" "openshift-install destroy cluster --dir ~/${cname} --log-level=info"; then
          echo "  ✗ destroy su bastion FALLITO per ${cname} — cartella locale, sno.env.${cname} e SNO_READY conservati" >&2
          return 1
        fi
        SNO_LAST_DESTROY_RAN=yes
        ;;
      1) echo "  → ~/${cname} assente sul bastion (nulla da distruggere lì)" ;;
      *)
        echo "  ✗ ssh verso il bastion fallita (rc=${_rc}) — destroy NON eseguito, stato conservato" >&2
        return 1
        ;;
    esac
  fi
  # Destroy locale solo se è l'unica copia di metadata.json
  if [[ "$_bastion_had_dir" != yes && -f "${dir}/metadata.json" ]]; then
    if ! command -v openshift-install &>/dev/null; then
      echo "  ✗ metadata.json locale ma openshift-install non installato — stato conservato" >&2
      return 1
    fi
    echo "  → destroy locale: ${dir}"
    if ! openshift-install destroy cluster --dir="$dir" --log-level=info; then
      echo "  ✗ destroy locale FALLITO per ${cname} — stato conservato" >&2
      return 1
    fi
    SNO_LAST_DESTROY_RAN=yes
  elif [[ -d "$dir" && "$_bastion_had_dir" != yes ]]; then
    echo "  → (nessun metadata.json locale — niente da distruggere sul laptop)"
  fi
  # keep-state (clear-failed): il retry ha bisogno di sno.env.<cluster> e dello slot in sno.env
  [[ "$_keep" == keep-state ]] && return 0
  rm -rf "$dir" "${SNO_DIR}/sno.env.${cname}" "${SNO_DIR}/${cname}.install.log" 2>/dev/null || true
  sno_env_remove_cluster_from_state "$cname"
  return 0
}

sno_ensure_instance_running() {
  local iid="$1"
  [[ -n "$iid" && "$iid" != "None" ]] || return 1
  local st
  st=$(aws ec2 describe-instances --instance-ids "$iid" --region "${AWS_REGION:-us-east-2}" \
    --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null) || return 1
  if [[ "$st" == "stopped" ]]; then
    echo "  → Starting instance $iid (was stopped)"
    aws ec2 start-instances --instance-ids "$iid" --region "${AWS_REGION:-us-east-2}" >/dev/null || return 1
    aws ec2 wait instance-running --instance-ids "$iid" --region "${AWS_REGION:-us-east-2}" || return 1
  fi
  return 0
}

# Bastion: start if stopped, ensure Elastic IP, refresh sno.env (used by SNO deploy option 3)
# Quanti SNO (standalone menu 3 e LAB): Enter = 1
prompt_sno_cluster_count() {
  local _n _max=5
  echo ""
  read -r -p "Quanti cluster SNO? [1-${_max}] (Enter=1): " _n </dev/tty || _n=
  _n=$(echo "${_n:-1}" | tr -d '[:space:]')
  [[ -z "$_n" ]] && _n=1
  if [[ ! "$_n" =~ ^[1-5]$ ]]; then
    option_picked "Inserisci un intero da 1 a ${_max} — uso 1"
    _n=1
  fi
  SNO_DEPLOY_COUNT="$_n"
  export SNO_DEPLOY_COUNT
  echo "  → ${SNO_DEPLOY_COUNT} cluster SNO"
}

# Con N>1: install paralleli sul bastion (≈45 min per batch, non N×45)
prompt_sno_parallel_deploy() {
  SNO_DEPLOY_PARALLEL="${SNO_DEPLOY_PARALLEL:-no}"
  SNO_DEPLOY_PARALLEL_MAX="${SNO_DEPLOY_PARALLEL_MAX:-1}"
  export SNO_DEPLOY_PARALLEL SNO_DEPLOY_PARALLEL_MAX
  [[ "${SNO_DEPLOY_COUNT:-1}" -le 1 ]] && return 0
  local _def _m
  _def="${SNO_DEPLOY_COUNT}"
  [[ "$_def" -gt 3 ]] && _def=3
  echo ""
  echo "  Ogni SNO IPI ~40-45 min. In sequenza: ~$(( SNO_DEPLOY_COUNT * 40 ))+ min."
  echo "  In parallelo sul bastion: ~45 min per batch (max consigliato 3) se bastion ≥ m7i.xlarge."
  read -r -p "Install parallelo sul bastion? [Y/n] (Enter=si): " _p </dev/tty || _p=
  [[ "${_p:-}" =~ ^[Nn]$ ]] && return 0
  SNO_DEPLOY_PARALLEL=yes
  read -r -p "Quanti install simultanei? [1-${SNO_DEPLOY_COUNT}] (Enter=${_def}): " _m </dev/tty || _m=
  _m=$(echo "${_m:-$_def}" | tr -d '[:space:]')
  [[ -z "$_m" ]] && _m="$_def"
  [[ "$_m" =~ ^[1-5]$ ]] || _m="$_def"
  if [[ "$_m" -gt "${SNO_DEPLOY_COUNT}" ]]; then
    _m="${SNO_DEPLOY_COUNT}"
  fi
  SNO_DEPLOY_PARALLEL_MAX="$_m"
  export SNO_DEPLOY_PARALLEL SNO_DEPLOY_PARALLEL_MAX
  echo "  → parallelo: fino a ${SNO_DEPLOY_PARALLEL_MAX} openshift-install sul bastion"
}

_sno_batch_base_name() {
  echo "$1" | sed -E 's/-[1-5]$//'
}

_sno_env_varname() {
  echo "$1" | tr '.-' '__'
}

# Rende il file source-abile: niente chiavi SNO_CLUSTER_*, niente "KEY= valore" (bash esegue il valore).
sno_scrub_env_file() {
  local f="$1" line key val q tmp changed=no
  [[ -f "$f" ]] || return 0
  tmp=$(mktemp "${TMPDIR:-/tmp}/envscrub.XXXXXX")
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]]; then
      printf '%s\n' "$line" >> "$tmp"
      continue
    fi
    if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      key="${BASH_REMATCH[1]}"
      val="${BASH_REMATCH[2]}"
      if [[ "$key" == SNO_CLUSTER_* ]]; then
        changed=yes
        continue
      fi
      if [[ "$val" != \'* && "$val" != \"* ]]; then
        val="${val#"${val%%[![:space:]]*}"}"
        if [[ "$val" == *[[:space:]]* || "$val" == *\$* || "$val" == *\`* || "$val" == *\;* ]]; then
          printf -v q '%q' "$val"
          val="$q"
          changed=yes
        elif [[ "${BASH_REMATCH[2]}" != "$val" ]]; then
          changed=yes
        fi
      fi
      printf '%s=%s\n' "$key" "$val" >> "$tmp"
    else
      echo "  ⚠ riga ignorata in ${f}: ${line}" >&2
      changed=yes
    fi
  done < "$f"
  if [[ "$changed" == yes ]]; then
    cat "$tmp" > "$f"
  fi
  rm -f "$tmp"
  return 0
}

# Scrive KEY=valore in modo che source non esegua il valore come comando.
_env_file_set_key() {
  local f="$1" key="$2" val="$3" q tmp
  [[ -f "$f" ]] || return 1
  if [[ ! "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    echo "ERROR: invalid env key: $key" >&2
    return 1
  fi
  printf -v q '%q' "$val"
  tmp=$(mktemp "${TMPDIR:-/tmp}/envset.XXXXXX")
  if grep -q "^${key}=" "$f" 2>/dev/null; then
    awk -v key="$key" -v q="$q" '$0 ~ "^" key "=" { print key "=" q; next } { print }' "$f" > "$tmp"
  else
    cp "$f" "$tmp"
    printf '%s=%s\n' "$key" "$q" >> "$tmp"
  fi
  cat "$tmp" > "$f"
  rm -f "$tmp"
}

sno_scrub_invalid_env_assignments() {
  sno_scrub_env_file "${SNO_DIR}/sno.env"
}

sno_safe_source_sno_env() {
  local f="${1:-${SNO_DIR}/sno.env}"
  sno_scrub_env_file "$f"
  # Un valore cancellato dal file non deve restare in memoria (source non fa unset)
  local _rv
  for _rv in SNO_READY_CLUSTERS ${!SNO_READY_*}; do unset "$_rv"; done
  # shellcheck disable=SC1090
  source "$f"
}

# Eseguito sul bastion prima di source ~/sno.env
sno_bastion_scrub_before_source() {
  local f="${1:-${SNO_ENV_FILE:-$HOME/sno.env}}"
  sno_scrub_env_file "$f"
  # shellcheck disable=SC1090
  source "$f"
}

sno_env_set_key() {
  local key="$1" val="$2" f="${SNO_DIR}/sno.env"
  [[ -f "$f" ]] || return 1
  chmod 600 "$f" 2>/dev/null || true
  _env_file_set_key "$f" "$key" "$val"
}

sno_env_delete_key() {
  local key="$1" f="${SNO_DIR}/sno.env"
  [[ -f "$f" ]] || return 0
  sed -i.bak "/^${key}=/d" "$f" 2>/dev/null && rm -f "${f}.bak"
  unset "$key" 2>/dev/null || true
}

# Dopo destroy parziale: togli cluster da SNO_READY_* e riallinea CLUSTER_NAME
sno_env_remove_cluster_from_state() {
  local cname="$1" _vn base
  local -a left=() c
  [[ -n "$cname" ]] || return 0
  _vn=$(_sno_env_varname "$cname")
  sno_env_delete_key "SNO_READY_${_vn}"
  sno_safe_source_sno_env 2>/dev/null || true
  if [[ -n "${SNO_READY_CLUSTERS:-}" ]]; then
    IFS=',' read -r -a _rc <<< "${SNO_READY_CLUSTERS}"
    for c in "${_rc[@]}"; do
      [[ -z "$c" || "$c" == "$cname" ]] && continue
      left+=("$c")
    done
    if [[ ${#left[@]} -gt 0 ]]; then
      sno_env_set_key SNO_READY_CLUSTERS "$(IFS=','; echo "${left[*]}")"
    else
      sno_env_delete_key SNO_READY_CLUSTERS
    fi
  fi
  if [[ "${CLUSTER_NAME:-}" == "$cname" ]]; then
    if [[ ${#left[@]} -gt 0 ]]; then
      sno_env_set_key CLUSTER_NAME "${left[0]}"
    else
      base="$(_sno_batch_base_name "$cname")"
      [[ -n "$base" ]] && sno_env_set_key CLUSTER_NAME "$base"
    fi
  fi
}

# Verifica cluster operativo sul bastion prima di SNO_READY
sno_verify_cluster_on_bastion() {
  local cname="$1"
  local SSH_OPTS
  SSH_OPTS=$(sno_bastion_ssh_opts)
  ssh $SSH_OPTS "ec2-user@${BASTION_PUBLIC_IP}" \
    "KUBECONFIG=~/${cname}/auth/kubeconfig timeout 90 oc get nodes -o jsonpath='{range .items[*]}{.metadata.name}:{.status.conditions[?(@.type==\"Ready\")].status}{\"\\n\"}{end}' 2>/dev/null" \
    | grep -q ':True$'
}

sno_mark_cluster_ready() {
  local cname="$1" _vn cur
  if ! sno_verify_cluster_on_bastion "$cname"; then
    option_picked "NON marcato Ready: ${cname} — oc get nodes non OK sul bastion (install incompleto)"
    return 1
  fi
  _vn=$(_sno_env_varname "$cname")
  sno_env_set_key "SNO_READY_${_vn}" yes
  sno_safe_source_sno_env 2>/dev/null || true
  cur="${SNO_READY_CLUSTERS:-}"
  if [[ ",${cur}," != *",${cname},"* ]]; then
    sno_env_set_key SNO_READY_CLUSTERS "${cur:+${cur},}${cname}"
  fi
}

# Subnet template per N>1 (stesso VPC, coppie /24 dedicate)
sno_ensure_subnet_templates_in_env() {
  sno_safe_source_sno_env
  [[ -n "${SNO_SUBNET_TEMPLATE_PUB:-}" && -n "${SNO_SUBNET_TEMPLATE_PRIV:-}" ]] && return 0
  local _priv
  _priv=$(echo "${PRIVATE_SUBNET_IDS:-}" | awk '{print $1}')
  [[ -n "${PUBLIC_SUBNET_ID:-}" ]] && sno_env_set_key SNO_SUBNET_TEMPLATE_PUB "${PUBLIC_SUBNET_ID}"
  [[ -n "$_priv" ]] && sno_env_set_key SNO_SUBNET_TEMPLATE_PRIV "$_priv"
}

sno_prepare_cluster_slot() {
  local idx="$1" total="$2" cname base
  cd "$SNO_DIR" || return 1
  # shellcheck disable=SC1091
  sno_safe_source_sno_env
  base="$(_sno_batch_base_name "${CLUSTER_NAME}")"
  if [[ "$total" -le 1 ]]; then
    cname="${CLUSTER_NAME}"
  else
    cname="${base}-${idx}"
  fi
  if [[ "$idx" -eq 1 ]]; then
    if [[ "$total" -gt 1 && "$CLUSTER_NAME" != "$cname" ]]; then
      sno_env_set_key CLUSTER_NAME "$cname"
    fi
    # shellcheck disable=SC1091
    sno_safe_source_sno_env
    echo "$cname"
    return 0
  fi
  sno_ensure_subnet_templates_in_env
  sno_env_set_key CLUSTER_NAME "$cname" || return 1
  # shellcheck disable=SC1091
  sno_safe_source_sno_env
  CLUSTER_LOG="${SNO_DIR}/sno-multi-deploy.log"
  touch "$CLUSTER_LOG"
  New_Subnets_In_VPC "$VPC_ID" "${SNO_SUBNET_TEMPLATE_PRIV}" "${SNO_SUBNET_TEMPLATE_PUB}" || return 1
  sno_env_set_key PUBLIC_SUBNET_ID "$PUBLIC_SUB_2a" || return 1
  sno_env_set_key PRIVATE_SUBNET_IDS "$PRIV_SUB_2a" || return 1
  sno_env_set_key SNO_CREATED_SUBNETS yes || return 1
  AZ=$(aws ec2 describe-subnets --subnet-ids "$PUBLIC_SUB_2a" --region "$AWS_REGION" \
    --query 'Subnets[0].AvailabilityZone' --output text) || { step_failed "ec2 describe-subnets $PUBLIC_SUB_2a" >&2; return 1; }
  sno_env_set_key AZ "$AZ" || return 1
  # shellcheck disable=SC1091
  sno_safe_source_sno_env
  echo "$cname"
}

sno_bastion_ensure_install_tools() {
  cd "$SNO_DIR" || return 1
  # shellcheck disable=SC1091
  sno_safe_source_sno_env
  local bkn KEY_FILE SSH_OPTS SNO_SCRIPT_BNAME _ocp_pin
  bkn="$(sno_bastion_key_name)"
  KEY_FILE="${SNO_DIR}/${bkn}.pem"
  SSH_OPTS=$(sno_bastion_ssh_opts)
  SNO_SCRIPT_BNAME=$(basename "${ROSA_SCRIPT_SELF}")
  _ocp_pin="${OPENSHIFT_VERSION:-${CLUSTER_OPENSHIFT_VERSION:-stable}}"
  if [[ "${SNO_BASTION_TOOLS_READY:-no}" != "yes" ]] || [[ "${SNO_BASTION_OCP_CLIENT_VERSION:-}" != "$_ocp_pin" ]]; then
    sno_upload_to_bastion || return 1
    sno_log_step "bastion install-tools start (pin ${_ocp_pin}, download ~5-10 min)"
    if ! ssh $SSH_OPTS "ec2-user@${BASTION_PUBLIC_IP}" "bash ~/${SNO_SCRIPT_BNAME} sno-bastion-install-tools"; then
      sno_log_step "bastion install-tools FAILED"
      return 1
    fi
    sno_log_step "bastion install-tools OK (pin ${_ocp_pin})"
    sno_env_set_key SNO_BASTION_TOOLS_READY yes
    sno_env_set_key SNO_BASTION_OCP_CLIENT_VERSION "$_ocp_pin"
  else
    sno_log_step "bastion install-tools cached (pin ${_ocp_pin})"
  fi
  return 0
}

sno_bastion_ssh_opts() {
  [[ -f "${SNO_DIR}/sno.env" ]] && sno_safe_source_sno_env
  local bkn KEY_FILE
  bkn="$(sno_bastion_key_name)"
  KEY_FILE="${SNO_DIR}/${bkn}.pem"
  echo "-i ${KEY_FILE} -o StrictHostKeyChecking=no -o LogLevel=ERROR -o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=240"
}

sno_upload_bastion_shared_assets() {
  cd "$SNO_DIR" || return 1
  # shellcheck disable=SC1091
  sno_safe_source_sno_env
  : "${BASTION_PUBLIC_IP:?}"
  local bkn KEY_FILE SSH_OPTS DEST
  bkn="$(sno_bastion_key_name)"
  KEY_FILE="${SNO_DIR}/${bkn}.pem"
  SSH_OPTS=$(sno_bastion_ssh_opts)
  DEST="ec2-user@${BASTION_PUBLIC_IP}"
  [[ -f "$KEY_FILE" ]] || { option_picked "Bastion key missing: $KEY_FILE"; return 1; }
  local elapsed=0
  until ssh $SSH_OPTS "$DEST" "true" 2>/dev/null; do
    [[ $elapsed -ge 120 ]] && { option_picked "SSH timeout on bastion"; return 1; }
    sleep 5; elapsed=$((elapsed+5))
  done
  [[ -f "${SNO_DIR}/pull-secret.json" ]] || {
    option_picked "Missing ${SNO_DIR}/pull-secret.json"
    return 1
  }
  scp $SSH_OPTS "${SNO_DIR}/pull-secret.json" "${ROSA_SCRIPT_SELF}" "$DEST:~/" || { step_failed "scp verso il bastion"; return 1; }
  ssh $SSH_OPTS "$DEST" "chmod +x ~/$(basename "${ROSA_SCRIPT_SELF}")" || { step_failed "ssh chmod sul bastion"; return 1; }
  ssh $SSH_OPTS "$DEST" "mkdir -p ~/.aws && chmod 700 ~/.aws" || { step_failed "ssh mkdir ~/.aws sul bastion"; return 1; }
  local _awsf
  for _awsf in credentials config; do
    [[ -f "$HOME/.aws/${_awsf}" ]] || continue
    scp $SSH_OPTS "$HOME/.aws/${_awsf}" "$DEST:~/.aws/" || { step_failed "scp ~/.aws/${_awsf}"; return 1; }
  done
  return 0
}

sno_upload_cluster_env_to_bastion() {
  local cname="$1" envf="${2:-${SNO_DIR}/sno.env.${cname}}"
  cd "$SNO_DIR" || return 1
  # shellcheck disable=SC1091
  sno_safe_source_sno_env
  local SSH_OPTS DEST
  SSH_OPTS=$(sno_bastion_ssh_opts)
  DEST="ec2-user@${BASTION_PUBLIC_IP}"
  [[ -f "$envf" ]] || return 1
  scp $SSH_OPTS "$envf" "${DEST}:~/sno.env.${cname}"
}

# Scarica kubeconfig da bastion per tutti i cluster in stato (menu / recovery)
sno_sync_credentials_from_bastion() {
  cd "$SNO_DIR" || return 1
  sno_safe_source_sno_env
  local c names=() _n _base _j _want
  while read -r c; do [[ -n "$c" ]] && names+=("$c"); done < <(sno_cluster_names_for_cleanup)
  _n="${SNO_DEPLOY_COUNT:-1}"
  _base="$(_sno_batch_base_name "${CLUSTER_NAME}")"
  if [[ "$_n" -gt 1 && -n "$_base" ]]; then
    local _j _w _seen
    for _j in $(seq 1 "$_n"); do
      _w="${_base}-${_j}"
      _seen=no
      for c in "${names[@]:-}"; do [[ "$c" == "$_w" ]] && _seen=yes; done
      [[ "$_seen" == no ]] && names+=("$_w")
    done
  fi
  [[ ${#names[@]} -gt 0 ]] || { option_picked "Nessun cluster in sno.env"; return 1; }
  local _ok=0
  for c in "${names[@]}"; do
    if sno_download_from_bastion_for "$c"; then
      sno_mark_cluster_ready "$c"
      _ok=$((_ok + 1))
    fi
  done
  echo "  → Credential scaricate: ${_ok}/${#names[@]}"
  [[ "$_ok" -gt 0 ]]
}

sno_download_from_bastion_for() {
  local cname="$1"
  cd "$SNO_DIR" || return 1
  # shellcheck disable=SC1091
  sno_safe_source_sno_env
  local SSH_OPTS DEST AUTH
  SSH_OPTS=$(sno_bastion_ssh_opts)
  DEST="ec2-user@${BASTION_PUBLIC_IP}"
  AUTH="${SNO_DIR}/${cname}/auth"
  mkdir -p "$AUTH"
  if ! ssh $SSH_OPTS "$DEST" "test -f ~/${cname}/auth/kubeconfig"; then
    option_picked "kubeconfig not on bastion for ${cname}"
    return 1
  fi
  scp $SSH_OPTS "${DEST}:~/${cname}/auth/kubeconfig" "$AUTH/" || { step_failed "scp kubeconfig di ${cname}"; return 1; }
  scp $SSH_OPTS "${DEST}:~/${cname}/auth/kubeadmin-password" "$AUTH/" || { step_failed "scp kubeadmin-password di ${cname}"; return 1; }
  echo "✓ Credentials in $AUTH"
}

sno_deploy_one_cluster_via_bastion() {
  local cname="${1:-}"
  cd "$SNO_DIR" || return 1
  # shellcheck disable=SC1091
  sno_safe_source_sno_env
  [[ -n "$cname" ]] || cname="${CLUSTER_NAME}"
  # Cluster già Ready: lo script sul bastion farebbe destroy+recreate (metadata.json presente) → non rilanciare
  if sno_cluster_ready_flag "$cname" && [[ "${SNO_FORCE_REDEPLOY:-}" != yes ]]; then
    sno_log_step "cluster ${cname} già SNO_READY — skip (nessun openshift-install). Per ricrearlo: SNO_FORCE_REDEPLOY=yes (distrugge il cluster) o ./rosa_hcp.sh sno-deploy-one ${cname}"
    return 0
  fi
  sno_persist_version_to_env
  sno_env_set_key CLUSTER_NAME "$cname" || return 1
  sno_safe_source_sno_env
  local SSH_OPTS SNO_SCRIPT_BNAME _env_remote
  SSH_OPTS=$(sno_bastion_ssh_opts)
  SNO_SCRIPT_BNAME=$(basename "${ROSA_SCRIPT_SELF}")
  _env_remote="~/sno.env.${cname}"
  if [[ "${SNO_DEPLOY_PARALLEL:-no}" != "yes" ]]; then
    sno_upload_to_bastion || return 1
    _env_remote="~/sno.env"
  fi
  sno_bastion_ensure_install_tools || return 1
  local _prc=0
  ssh $SSH_OPTS "ec2-user@${BASTION_PUBLIC_IP}" "pgrep -f 'openshift-install.*${cname}'" >/dev/null 2>&1 || _prc=$?
  if [[ "$_prc" -eq 0 ]]; then
    option_picked "Install già in corso su bastion per ${cname} — non avviare un secondo deploy"
    return 1
  elif [[ "$_prc" -ne 1 ]]; then
    step_failed "verifica install in corso sul bastion (ssh rc=${_prc})"; return 1
  fi
  sno_log_step "bastion openshift-install create-cluster ${cname} (remote, long-running)"
  if ! ssh $SSH_OPTS "ec2-user@${BASTION_PUBLIC_IP}" \
    "SNO_ENV_FILE=${_env_remote} bash ~/${SNO_SCRIPT_BNAME} sno-bastion-create-cluster"; then
    sno_log_step "bastion create-cluster FAILED ${cname}"
    return 1
  fi
  sno_log_step "download kubeconfig ${cname} from bastion"
  sno_download_from_bastion_for "$cname" || return 1
  sno_log_step "cluster ${cname} credentials on laptop"
  return 0
}

# Prepara sno.env.<cluster> per ogni slot (subnet in sequenza, install poi in parallelo)
sno_prepare_all_cluster_env_files() {
  local total="$1"
  local -n _out_names="${2:?}"
  local i cname _bak="${SNO_DIR}/sno.env._batch_base"
  umask 077
  cd "$SNO_DIR" || return 1
  cp sno.env "$_bak" || return 1
  _out_names=()
  for i in $(seq 1 "$total"); do
    cp "$_bak" "${SNO_DIR}/sno.env" || return 1
    if [[ "$i" -gt 1 ]]; then
      # shellcheck disable=SC1091
      sno_safe_source_sno_env
      sno_ensure_subnet_templates_in_env
      # shellcheck disable=SC1091
      sno_safe_source_sno_env
    fi
    cname=$(sno_prepare_cluster_slot "$i" "$total") || return 1
    cp "${SNO_DIR}/sno.env" "${SNO_DIR}/sno.env.${cname}" || return 1
    _out_names+=("$cname")
  done
  cp "$_bak" "${SNO_DIR}/sno.env"
  sno_chmod_secrets
  return 0
}

sno_run_parallel_installs_on_bastion() {
  local -n _names="${1:?}"
  local max_jobs="${SNO_DEPLOY_PARALLEL_MAX:-1}" SSH_OPTS SNO_SCRIPT_BNAME cname logf
  cd "$SNO_DIR" || return 1
  # shellcheck disable=SC1091
  sno_safe_source_sno_env
  SSH_OPTS=$(sno_bastion_ssh_opts)
  SNO_SCRIPT_BNAME=$(basename "${ROSA_SCRIPT_SELF}")
  sno_upload_bastion_shared_assets || return 1
  for cname in "${_names[@]}"; do
    if sno_cluster_ready_flag "$cname" && [[ "${SNO_FORCE_REDEPLOY:-}" != yes ]]; then continue; fi
    sno_upload_cluster_env_to_bastion "$cname" || return 1
  done
  sno_bastion_ensure_install_tools || return 1
  echo ""
  echo "  → Avvio install parallelo (log: ${SNO_DIR}/<cluster>.install.log)"
  for cname in "${_names[@]}"; do
    if sno_cluster_ready_flag "$cname" && [[ "${SNO_FORCE_REDEPLOY:-}" != yes ]]; then
      echo "    skip ${cname}: già SNO_READY (SNO_FORCE_REDEPLOY=yes per ricrearlo)"
      continue
    fi
    while [[ $(jobs -rp 2>/dev/null | wc -l | tr -d ' ') -ge $max_jobs ]]; do
      sleep 15
    done
    logf="${SNO_DIR}/${cname}.install.log"
    : >"$logf"
    ssh $SSH_OPTS "ec2-user@${BASTION_PUBLIC_IP}" \
      "SNO_ENV_FILE=~/sno.env.${cname} bash ~/${SNO_SCRIPT_BNAME} sno-bastion-create-cluster" \
      >>"$logf" 2>&1 &
    echo "    started ${cname} — tail -f ${logf}"
  done
  wait || true
  local _ok=0 _bad=0
  for cname in "${_names[@]}"; do
    if sno_download_from_bastion_for "$cname" && sno_mark_cluster_ready "$cname"; then
      _ok=$((_ok + 1))
    else
      _bad=$((_bad + 1))
      option_picked "Install/download failed for ${cname} — see ${SNO_DIR}/${cname}.install.log"
    fi
  done
  [[ "$_bad" -eq 0 ]]
}

sno_ensure_bastion_ready() {
  cd "$SNO_DIR" || return 1
  # shellcheck disable=SC1091
  sno_safe_source_sno_env
  : "${BASTION_INSTANCE_ID:?}"
  : "${CLUSTER_NAME:?}"
  local KEY_NAME
  KEY_NAME="$(sno_bastion_key_name)"
  sno_ensure_instance_running "$BASTION_INSTANCE_ID" || { step_failed "avvio bastion $BASTION_INSTANCE_ID"; return 1; }
  if [[ -n "${BASTION_EIP_ALLOC_ID:-}" ]] && aws ec2 describe-addresses \
      --allocation-ids "$BASTION_EIP_ALLOC_ID" --region "$AWS_REGION" &>/dev/null; then
    local _assoc
    _assoc=$(aws ec2 describe-addresses --allocation-ids "$BASTION_EIP_ALLOC_ID" --region "$AWS_REGION" \
      --query 'Addresses[0].InstanceId' --output text 2>/dev/null || true)
    if [[ "$_assoc" != "$BASTION_INSTANCE_ID" ]]; then
      aws ec2 associate-address --instance-id "$BASTION_INSTANCE_ID" \
        --allocation-id "$BASTION_EIP_ALLOC_ID" --region "$AWS_REGION" >/dev/null \
        || { step_failed "ec2 associate-address"; return 1; }
    fi
    BASTION_PUBLIC_IP=$(aws ec2 describe-addresses --allocation-ids "$BASTION_EIP_ALLOC_ID" \
      --region "$AWS_REGION" --query 'Addresses[0].PublicIp' --output text) || BASTION_PUBLIC_IP=""
  else
    BASTION_PUBLIC_IP=$(aws ec2 describe-instances --instance-ids "$BASTION_INSTANCE_ID" --region "$AWS_REGION" \
      --query 'Reservations[0].Instances[0].PublicIpAddress' --output text) || BASTION_PUBLIC_IP=""
  fi
  [[ -n "$BASTION_PUBLIC_IP" && "$BASTION_PUBLIC_IP" != "None" ]] || { step_failed "IP pubblico del bastion"; return 1; }
  sno_env_set_key BASTION_PUBLIC_IP "$BASTION_PUBLIC_IP" || return 1
  echo "  Bastion SSH: ec2-user@${BASTION_PUBLIC_IP} (key ${SNO_DIR}/${KEY_NAME}.pem)"
}

LAB_ENV="${SNO_DIR}/hub-n-sno-lab.env"
LAB_BASE_DOMAIN="${LAB_SNO_BASE_DOMAIN:-sno.internal}"
LAB_BASTION_NAME="hub-n-sno-lab-bastion"
LAB_BASTION_KEY="hub-n-sno-lab-bastion"

_lab_sg_allow_from_sg() {
  local target_sg="$1" from_sg="$2" port="$3" desc="${4:-lab-vpc}"
  [[ -n "$target_sg" && -n "$from_sg" && "$from_sg" != "None" ]] || return 0
  aws ec2 authorize-security-group-ingress --group-id "$target_sg" --region "$AWS_REGION" \
    --ip-permissions "IpProtocol=tcp,FromPort=${port},ToPort=${port},UserIdGroupPairs=[{GroupId=${from_sg},Description=${desc}}]" \
    --output text --query 'Return' >/dev/null 2>&1 || true
}

_lab_cluster_varname() { echo "$1" | tr '.-' '__'; }

_lab_env_set() {
  _env_file_set_key "$LAB_ENV" "$1" "$2"
}

lab_source_env() {
  [[ -f "${LAB_ENV:-}" ]] || return 1
  sno_scrub_env_file "$LAB_ENV"
  # shellcheck disable=SC1090
  source "$LAB_ENV"
}

_lab_sg_allow_from_cidr() {
  local target_sg="$1" cidr="$2" port="$3" desc="${4:-lab-vpc-cidr}"
  aws ec2 authorize-security-group-ingress --group-id "$target_sg" --region "$AWS_REGION" \
    --ip-permissions "IpProtocol=tcp,FromPort=${port},ToPort=${port},IpRanges=[{CidrIp=${cidr},Description=${desc}}]" \
    --output text --query 'Return' >/dev/null 2>&1 || true
}

_lab_find_sno_master() {
  local vpc="$1" cluster="$2"
  aws ec2 describe-instances --region "$AWS_REGION" \
    --filters "Name=vpc-id,Values=$vpc" "Name=tag:Name,Values=${cluster}*master-0" \
    --query 'Reservations[0].Instances[0].[InstanceId,PrivateIpAddress,SecurityGroups[0].GroupId]' \
    --output text 2>/dev/null
}

_lab_sync_api_dns() {
  local zone="$1" ip="$2" cluster="$3" domain="$4"
  [[ -n "$zone" && -n "$ip" ]] || return 1
  aws route53 change-resource-record-sets --hosted-zone-id "$zone" --change-batch "$(cat <<EOJSON
{"Changes":[{"Action":"UPSERT","ResourceRecordSet":{"Name":"api.${cluster}.${domain}.","Type":"A","TTL":60,"ResourceRecords":[{"Value":"${ip}"}]}}]}
EOJSON
)" >/dev/null
}

_lab_rosa_worker_sg() {
  local vpc="$1" hub="$2" sg i priv
  # I worker HCP non si chiamano <hub>-worker: il nome è l'id infrastruttura (es. q9z0d3…).
  # La subnet privata del hub, scritta in hub-n-sno-lab.env, li identifica.
  priv="${LAB_HUB_PRIV_SUBNET:-}"
  for i in 1 2 3 4; do
    sg=$(aws ec2 describe-instances --region "$AWS_REGION" \
      --filters "Name=vpc-id,Values=$vpc" "Name=instance-state-name,Values=running,pending" \
                "Name=tag:Name,Values=${hub}*worker*" \
      --query 'Reservations[].Instances[].SecurityGroups[].GroupId | [0]' --output text 2>/dev/null || true)
    if [[ -z "$sg" || "$sg" == "None" ]] && [[ -n "$priv" ]]; then
      sg=$(aws ec2 describe-instances --region "$AWS_REGION" \
        --filters "Name=vpc-id,Values=$vpc" "Name=subnet-id,Values=$priv" \
                  "Name=instance-state-name,Values=running,pending" \
        --query 'Reservations[].Instances[].SecurityGroups[].GroupId | [0]' --output text 2>/dev/null || true)
    fi
    if [[ -z "$sg" || "$sg" == "None" ]]; then
      sg=$(aws ec2 describe-security-groups --region "$AWS_REGION" \
        --filters "Name=vpc-id,Values=$vpc" \
        --query "SecurityGroups[?contains(GroupName, '${hub}')].GroupId | [0]" --output text 2>/dev/null || true)
    fi
    [[ -n "$sg" && "$sg" != "None" ]] && { echo "$sg"; return 0; }
    [[ "$i" -lt 4 ]] && sleep 15
  done
  return 0
}

# Stores the zones of the lab. Quoted by hand: sno_scrub_env_file leaves quoted values untouched.
lab_record_dns_zones() {
  LAB_PRIVATE_ZONE_ID="$PRIVATE_HOSTED_ZONE_ID"
  LAB_PUBLIC_ZONE_ID="${PUBLIC_HOSTED_ZONE_ID:-$PRIVATE_HOSTED_ZONE_ID}"
  LAB_OWNED_ZONE_IDS="${SNO_OWNED_ZONE_IDS:-}"
  {
    echo "LAB_PRIVATE_ZONE_ID=$LAB_PRIVATE_ZONE_ID"
    echo "LAB_PUBLIC_ZONE_ID=$LAB_PUBLIC_ZONE_ID"
    echo "LAB_OWNED_ZONE_IDS=\"$LAB_OWNED_ZONE_IDS\""
  } >> "$LAB_ENV"
}

lab_find_or_create_private_dns() {
  local vpc="$1" region="$2" domain="$3"
  local zid
  zid=$(aws route53 list-hosted-zones-by-vpc --vpc-id "$vpc" --vpc-region "$region" \
    --query "HostedZones[?Config.PrivateZone==\`true\` && Name==\`${domain}.\`].Id" --output text 2>/dev/null) \
    || { step_failed "route53 list-hosted-zones-by-vpc"; return 1; }
  zid=$(awk 'NR == 1 { print $1 }' <<< "$zid")
  if [[ -n "$zid" && "$zid" != "None" ]]; then
    PRIVATE_HOSTED_ZONE_ID="${zid#/hostedzone/}"
    HOSTED_ZONE_ID="${HOSTED_ZONE_ID:-$PRIVATE_HOSTED_ZONE_ID}"
    PUBLIC_HOSTED_ZONE_ID="${PUBLIC_HOSTED_ZONE_ID:-$PRIVATE_HOSTED_ZONE_ID}"
    echo "  Reusing private zone ${domain}: $PRIVATE_HOSTED_ZONE_ID"
    SNO_OWNED_ZONE_IDS=""
    return 0
  fi
  sno_create_route53_zones "$vpc" "$region" "$domain"
}

lab_finalize_spoke_network() {
  local cluster="$1" spoke_priv_sg="${2:-}"
  local master_id master_ip master_sg hub_sg bastion_sg
  read -r master_id master_ip master_sg <<< "$(_lab_find_sno_master "$LAB_VPC_ID" "$cluster")"
  [[ -n "$master_id" && "$master_id" != "None" ]] || return 1
  sno_ensure_instance_running "$master_id" || { step_failed "avvio master di ${cluster}"; return 1; }
  read -r _ master_ip master_sg <<< "$(_lab_find_sno_master "$LAB_VPC_ID" "$cluster")"
  _lab_sync_api_dns "$LAB_PRIVATE_ZONE_ID" "$master_ip" "$cluster" "$LAB_BASE_DOMAIN" \
    || { step_failed "record DNS api.${cluster}.${LAB_BASE_DOMAIN}"; return 1; }
  # shellcheck disable=SC1091
  [[ -f "$LAB_ENV" ]] && lab_source_env
  hub_sg="${LAB_ROSA_WORKER_SG:-}"
  if [[ -z "$hub_sg" || "$hub_sg" == "None" ]]; then
    hub_sg=$(_lab_rosa_worker_sg "$LAB_VPC_ID" "${LAB_HUB_CLUSTER:-}")
    [[ -n "$hub_sg" && "$hub_sg" != "None" ]] && _lab_env_set LAB_ROSA_WORKER_SG "$hub_sg"
  fi
  bastion_sg="${LAB_BASTION_SG_ID:-}"
  [[ -n "$bastion_sg" ]] && _lab_sg_allow_from_sg "$master_sg" "$bastion_sg" 6443 "lab-bastion-api"
  [[ -n "$bastion_sg" ]] && _lab_sg_allow_from_sg "$master_sg" "$bastion_sg" 443 "lab-bastion-https"
  [[ -n "$hub_sg" && "$hub_sg" != "None" ]] && _lab_sg_allow_from_sg "$master_sg" "$hub_sg" 6443 "lab-rosa-api"
  [[ -n "$hub_sg" && "$hub_sg" != "None" ]] && _lab_sg_allow_from_sg "$master_sg" "$hub_sg" 443 "lab-rosa-https"
  [[ -n "$hub_sg" && "$hub_sg" != "None" ]] && _lab_sg_allow_from_sg "$master_sg" "$hub_sg" 22623 "lab-rosa-kubelet"
  [[ -n "$hub_sg" && "$hub_sg" != "None" ]] && _lab_sg_allow_from_sg "$master_sg" "$hub_sg" 22624 "lab-rosa-mco"
  [[ -n "${LAB_VPC_CIDR:-}" ]] && _lab_sg_allow_from_cidr "$master_sg" "$LAB_VPC_CIDR" 6443 "lab-vpc-6443"
  [[ -n "${LAB_VPC_CIDR:-}" ]] && _lab_sg_allow_from_cidr "$master_sg" "$LAB_VPC_CIDR" 443 "lab-vpc-443"
  local _other
  for _other in ${LAB_SNO_MASTER_SGS:-}; do
    [[ -n "$_other" && "$_other" != "$master_sg" ]] && _lab_sg_allow_from_sg "$master_sg" "$_other" 6443 "lab-sno-sno"
  done
  local _mgs="${LAB_SNO_MASTER_SGS:-}"
  _mgs="${_mgs#"${_mgs%%[![:space:]]*}"}"
  _mgs="${_mgs%"${_mgs##*[![:space:]]}"}"
  if [[ -n "$master_sg" && " ${_mgs} " != *" ${master_sg} "* ]]; then
    _mgs="${_mgs:+${_mgs} }${master_sg}"
  fi
  _lab_env_set LAB_SNO_MASTER_SGS "$_mgs"
  local _vn; _vn=$(echo "$cluster" | tr '.-' '__')
  echo "LAB_SNO_API_${_vn}=https://api.${cluster}.${LAB_BASE_DOMAIN}:6443" >> "$LAB_ENV"
  echo "LAB_SNO_MASTER_IP_${_vn}=${master_ip}" >> "$LAB_ENV"
  return 0
}

# La private key di una key pair EC2 non si riscarica. Se il PEM è in old/ e la chiave pubblica coincide, lo rimettiamo a posto.
# Se non c'è da nessuna parte e nessuna istanza la usa, la key pair orfana si ricrea e il lab prosegue.
lab_pem_matches_key_pair() {
  local pem="$1" name="$2" region="$3" aws_pub local_pub
  [[ -f "$pem" ]] || return 1
  aws_pub=$(aws ec2 describe-key-pairs --key-names "$name" --include-public-key --region "$region" \
    --query 'KeyPairs[0].PublicKey' --output text 2>/dev/null || true)
  [[ -n "$aws_pub" && "$aws_pub" != "None" ]] || return 1
  local_pub=$(ssh-keygen -y -f "$pem" 2>/dev/null || true)
  [[ -n "$local_pub" ]] || return 1
  [[ "$(awk '{print $2}' <<<"$aws_pub")" == "$(awk '{print $2}' <<<"$local_pub")" ]]
}

lab_materialize_bastion_key() {
  local name="$1" dest="$2" region="$3" candidate in_use
  [[ -f "$dest" ]] && return 0
  if aws ec2 describe-key-pairs --key-names "$name" --region "$region" >/dev/null 2>&1; then
    for candidate in "${SNO_DIR}/old/${name}.pem" "${SNO_DIR}/old/"*"${name}.pem"; do
      [[ -f "$candidate" ]] || continue
      if lab_pem_matches_key_pair "$candidate" "$name" "$region"; then
        cp "$candidate" "$dest"
        chmod 400 "$dest"
        echo "  ✓ Bastion key recuperata da ${candidate}"
        return 0
      fi
    done
    in_use=$(aws ec2 describe-instances --region "$region" \
      --filters "Name=key-name,Values=${name}" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
      --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null || true)
    if [[ -n "$in_use" && "$in_use" != "None" ]]; then
      option_picked "Key pair ${name} è usata da ${in_use} e il PEM non c'è sul laptop. Il lab non può entrare in SSH."
      return 1
    fi
    echo "  → Key pair ${name} in AWS senza PEM e senza istanze: la ricreo"
    aws ec2 delete-key-pair --key-name "$name" --region "$region" || { step_failed "ec2 delete-key-pair $name"; return 1; }
  fi
  umask 077
  if ! aws ec2 create-key-pair --key-name "$name" --query KeyMaterial --output text --region "$region" > "$dest" \
      || [[ ! -s "$dest" ]]; then
    rm -f "$dest"
    step_failed "ec2 create-key-pair $name"; return 1
  fi
  chmod 400 "$dest"
  echo "  ✓ Bastion key: $dest"
  return 0
}

lab_ensure_shared_bastion() {
  cd "$SNO_DIR" || return 1
  # shellcheck disable=SC1091
  lab_source_env
  : "${LAB_VPC_ID:?}" : "${LAB_HUB_PUB_SUBNET:?}" : "${AWS_REGION:?}"
  local KEY_FILE="${SNO_DIR}/${LAB_BASTION_KEY}.pem" KEY_NAME="$LAB_BASTION_KEY"
  local SG_NAME="hub-n-sno-lab-bastion-sg" MYIP SG_ID

  MYIP=$(curl -4 -s --max-time 5 ifconfig.me 2>/dev/null || curl -4 -s --max-time 5 ifconfig.co 2>/dev/null || echo "0.0.0.0/0")

  lab_materialize_bastion_key "$KEY_NAME" "$KEY_FILE" "$AWS_REGION" || return 1

  SG_ID=$(aws ec2 describe-security-groups --region "$AWS_REGION" \
    --filters "Name=vpc-id,Values=$LAB_VPC_ID" "Name=group-name,Values=$SG_NAME" \
    --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null) || { step_failed "ec2 describe-security-groups"; return 1; }
  if [[ "$SG_ID" == "None" || -z "$SG_ID" ]]; then
    SG_ID=$(aws ec2 create-security-group --group-name "$SG_NAME" \
      --description "Shared lab bastion for ROSA hub + SNO spokes" --vpc-id "$LAB_VPC_ID" \
      --query GroupId --output text --region "$AWS_REGION") && is_aws_id sg "$SG_ID" \
      || { step_failed "ec2 create-security-group $SG_NAME"; return 1; }
    if ! aws ec2 authorize-security-group-ingress --group-id "$SG_ID" --region "$AWS_REGION" \
        --ip-permissions "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=${MYIP}/32,Description=ssh}]" 2>/dev/null \
      && ! aws ec2 authorize-security-group-ingress --group-id "$SG_ID" --protocol tcp --port 22 --cidr 0.0.0.0/0 --region "$AWS_REGION" 2>/dev/null; then
      # without the rule the group is useless, and a retry would reuse it as it is
      aws ec2 delete-security-group --group-id "$SG_ID" --region "$AWS_REGION" 2>/dev/null || true
      step_failed "ec2 authorize-security-group-ingress"; return 1
    fi
  fi
  _lab_env_set LAB_BASTION_SG_ID "$SG_ID" || return 1

  local IID
  IID=$(aws ec2 describe-instances --region "$AWS_REGION" \
    --filters "Name=tag:Name,Values=$LAB_BASTION_NAME" "Name=instance-state-name,Values=running,pending,stopping,stopped" \
    --query 'Reservations[0].Instances[0].InstanceId' --output text 2>/dev/null) || { step_failed "ec2 describe-instances (bastion)"; return 1; }

  if [[ "$IID" == "None" || -z "$IID" ]]; then
    local AMI_ID
    AMI_ID=$(aws ec2 describe-images --owners amazon --region "$AWS_REGION" \
      --filters "Name=name,Values=al2023-ami-2023*" "Name=architecture,Values=x86_64" \
      --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text) && is_aws_id ami "$AMI_ID" \
      || { step_failed "ec2 describe-images"; return 1; }
    IID=$(aws ec2 run-instances --image-id "$AMI_ID" --instance-type t3.large \
      --subnet-id "$LAB_HUB_PUB_SUBNET" --security-group-ids "$SG_ID" \
      --associate-public-ip-address --key-name "$KEY_NAME" \
      --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=${LAB_BASTION_NAME}},{Key=Lab,Value=hub-n-sno}]" \
      --query 'Instances[0].InstanceId' --output text --region "$AWS_REGION") && is_aws_id i "$IID" \
      || { step_failed "ec2 run-instances (bastion)"; return 1; }
  fi
  _lab_env_set LAB_BASTION_INSTANCE_ID "$IID" || return 1
  sno_ensure_instance_running "$IID" || { step_failed "avvio bastion $IID"; return 1; }
  aws ec2 wait instance-running --instance-ids "$IID" --region "$AWS_REGION" || { step_failed "ec2 wait instance-running $IID"; return 1; }

  local EIP_ALLOC _eip
  EIP_ALLOC="${LAB_BASTION_EIP_ALLOC_ID:-}"
  if [[ -n "$EIP_ALLOC" ]] && aws ec2 describe-addresses --allocation-ids "$EIP_ALLOC" --region "$AWS_REGION" &>/dev/null; then
    _eip=$(aws ec2 describe-addresses --allocation-ids "$EIP_ALLOC" --region "$AWS_REGION" \
      --query 'Addresses[0].InstanceId' --output text 2>/dev/null || true)
    if [[ "$_eip" != "$IID" ]]; then
      aws ec2 associate-address --instance-id "$IID" --allocation-id "$EIP_ALLOC" --region "$AWS_REGION" >/dev/null \
        || { step_failed "ec2 associate-address"; return 1; }
    fi
  else
    EIP_ALLOC=$(aws ec2 allocate-address --domain vpc --region "$AWS_REGION" --query AllocationId --output text) \
      && is_aws_id eipalloc "$EIP_ALLOC" || { step_failed "ec2 allocate-address (bastion)"; return 1; }
    _lab_env_set LAB_BASTION_EIP_ALLOC_ID "$EIP_ALLOC" || return 1
    aws ec2 associate-address --instance-id "$IID" --allocation-id "$EIP_ALLOC" --region "$AWS_REGION" >/dev/null \
      || { step_failed "ec2 associate-address"; return 1; }
  fi
  local BIP
  BIP=$(aws ec2 describe-addresses --allocation-ids "$EIP_ALLOC" --region "$AWS_REGION" --query 'Addresses[0].PublicIp' --output text) || BIP=""
  [[ -n "$BIP" && "$BIP" != "None" ]] || { step_failed "IP pubblico del bastion"; return 1; }

  _lab_env_set LAB_BASTION_PUBLIC_IP "$BIP" || return 1
  echo "  ✓ Shared bastion: ec2-user@${BIP} key ${KEY_FILE}"
}

lab_write_spoke_sno_env() {
  local cluster="$1" pub="$2" priv="$3" az="$4"
  # shellcheck disable=SC1091
  [[ -f "$LAB_ENV" ]] && lab_source_env
  cat > "${SNO_DIR}/sno.env.${cluster}" <<EOF
# hub-n-sno lab spoke ${cluster}
AWS_REGION=${AWS_REGION}
CLUSTER_NAME=${cluster}
BASE_DOMAIN=${LAB_BASE_DOMAIN}
SNO_VPC_REUSED=yes
SNO_CREATED_SUBNETS=yes
SNO_INSTANCE_TYPE=${LAB_SNO_INSTANCE_TYPE:-r6i.xlarge}

VPC_ID=${LAB_VPC_ID}
VPC_CIDR=${LAB_VPC_CIDR}
AZ=${az}

PUBLIC_SUBNET_ID=${pub}
PRIVATE_SUBNET_IDS="${priv}"

HOSTED_ZONE_ID=${LAB_PUBLIC_ZONE_ID}
PUBLIC_HOSTED_ZONE_ID=${LAB_PUBLIC_ZONE_ID}
PRIVATE_HOSTED_ZONE_ID=${LAB_PRIVATE_ZONE_ID}
SNO_OWNED_ZONE_IDS="${LAB_OWNED_ZONE_IDS:-}"

BASTION_NAME=${LAB_BASTION_NAME}
BASTION_KEY_NAME=${LAB_BASTION_KEY}
BASTION_SG_ID=${LAB_BASTION_SG_ID}
BASTION_INSTANCE_ID=${LAB_BASTION_INSTANCE_ID}
BASTION_PUBLIC_IP=${LAB_BASTION_PUBLIC_IP}
BASTION_EIP_ALLOC_ID=${LAB_BASTION_EIP_ALLOC_ID:-}
OPENSHIFT_VERSION=${OPENSHIFT_VERSION:-}
SNO_RELEASE_IMAGE_OVERRIDE=${SNO_RELEASE_IMAGE_OVERRIDE:-}
EOF
}

lab_install_one_spoke() {
  local cluster="$1" pub="$2" priv="$3" az="$4"
  local _spoke_stats_ok=no
  trap '[[ "${_spoke_stats_ok:-no}" == yes ]] || stats_workflow_result "sno_install" fail "context=lab" "requested=1" "ok=0"' RETURN
  local KEY_FILE="${SNO_DIR}/${LAB_BASTION_KEY}.pem" SSH_OPTS SNO_SCRIPT_BNAME
  # shellcheck disable=SC1091
  lab_source_env
  lab_write_spoke_sno_env "$cluster" "$pub" "$priv" "$az" || return 1
  cp "${SNO_DIR}/sno.env.${cluster}" "${SNO_DIR}/sno.env" || return 1
  sno_upload_to_bastion || return 1
  SSH_OPTS="-i ${KEY_FILE} -o StrictHostKeyChecking=no -o ConnectTimeout=10 -o ServerAliveInterval=30 -o ServerAliveCountMax=10"
  SNO_SCRIPT_BNAME=$(basename "${ROSA_SCRIPT_SELF}")
  # shellcheck disable=SC1091
  lab_source_env
  local _ocp_pin="${OPENSHIFT_VERSION:-stable}"
  if [[ "${LAB_BASTION_TOOLS_READY:-no}" != "yes" ]] || [[ "${LAB_BASTION_OCP_CLIENT_VERSION:-}" != "$_ocp_pin" ]]; then
    ssh $SSH_OPTS "ec2-user@${LAB_BASTION_PUBLIC_IP}" "bash ~/${SNO_SCRIPT_BNAME} sno-bastion-install-tools" || return 1
    _lab_env_set LAB_BASTION_TOOLS_READY yes
    _lab_env_set LAB_BASTION_OCP_CLIENT_VERSION "$_ocp_pin"
  fi
  echo "==> Deploying spoke $cluster (~40-50 min)..."
  ssh $SSH_OPTS "ec2-user@${LAB_BASTION_PUBLIC_IP}" \
    "SNO_ENV_FILE=~/sno.env bash ~/${SNO_SCRIPT_BNAME} sno-bastion-create-cluster" || return 1
  sno_download_from_bastion_for "$cluster" || return 1
  lab_finalize_spoke_network "$cluster" || return 1
  _vn=$(_lab_cluster_varname "$cluster")
  _lab_env_set "LAB_SNO_READY_${_vn}" yes
  _spoke_stats_ok=yes
  stats_sno_install_one_ok lab
  trap - RETURN
}

lab_print_access_summary() {
  # shellcheck disable=SC1091
  lab_source_env
  local hub_api hub_console kc sumf pem
  hub_api=$(rosa describe cluster -c "$LAB_HUB_CLUSTER" -o json 2>/dev/null | jq -r '.api.url // empty' || true)
  hub_console=$(rosa describe cluster -c "$LAB_HUB_CLUSTER" -o json 2>/dev/null | jq -r '.console.url // empty' || true)
  pem="${SNO_DIR}/${LAB_BASTION_KEY}.pem"
  sumf="${SNO_DIR}/lab-access-${LAB_HUB_CLUSTER}.txt"
  {
    echo "LAB ACCESS — $(date) — ${LAB_HUB_CLUSTER}"
    echo ""
    echo "== ROSA HCP hub (Internet) =="
    echo "Cluster:  ${LAB_HUB_CLUSTER}"
    echo "API:      ${hub_api:-rosa describe cluster -c ${LAB_HUB_CLUSTER}}"
    echo "Console:  ${hub_console:-rosa describe cluster -c ${LAB_HUB_CLUSTER}}"
    echo "Login:    rosa create admin --cluster=${LAB_HUB_CLUSTER}"
    echo "          oc login ${hub_api} --username cluster-admin"
    echo ""
    echo "== Bastion unico (VPC ${LAB_VPC_ID}) =="
    echo "ssh -i ${pem} ec2-user@${LAB_BASTION_PUBLIC_IP}"
    echo ""
    echo "== SNO spoke (privati — hub VPC) =="
  } | tee "$sumf"
  local i c
  for i in $(seq 1 "${LAB_SNO_COUNT}"); do
    c="${LAB_SNO_PREFIX}-${i}"
    kc="${SNO_DIR}/${c}/auth/kubeconfig"
    {
      echo "Spoke $i: ${c}"
      echo "  API:     https://api.${c}.${LAB_BASE_DOMAIN}:6443"
      echo "  Da bastion: export KUBECONFIG=~/${c}/auth/kubeconfig && oc get nodes"
      echo "  Da laptop:  export KUBECONFIG=${kc} && oc get nodes"
      [[ -f "$kc" ]] && echo "  kubeconfig: ${kc} (OK)" || echo "  kubeconfig: scp -i ${pem} ec2-user@${LAB_BASTION_PUBLIC_IP}:~/${c}/auth/kubeconfig ${SNO_DIR}/${c}/auth/"
    } | tee -a "$sumf"
  done
  {
    echo ""
    echo "== ACM/MCE =="
    echo "Import spoke dall'hub; API private sopra. Stato: ${LAB_ENV}"
    echo "Log: ${SNO_DIR}/hub-n-sno-lab.log"
  } | tee -a "$sumf"
  echo ""
  echo "================================================================"
  echo "  LAB READY — riepilogo salvato: ${sumf}"
  echo "================================================================"
}

lab_spoke_is_ready() {
  grep -q "^LAB_SNO_READY_$(_lab_cluster_varname "$1")=yes" "$LAB_ENV" 2>/dev/null
}

# Spokes of the current lab not marked LAB_SNO_READY (one per line)
lab_pending_spokes() {
  local i c
  for ((i = 1; i <= ${LAB_SNO_COUNT:-0}; i++)); do
    c="${LAB_SNO_PREFIX:-}-${i}"
    lab_spoke_is_ready "$c" || echo "$c"
  done
  return 0
}

# Runs on the bastion: $1 = cluster name
lab_spoke_probe_script() {
  cat <<'PROBE'
c="$1"
if pgrep -f "[o]penshift-install .*[ =/]${c}( |\$)" >/dev/null 2>&1; then echo busy
elif [ ! -f "$HOME/$c/metadata.json" ]; then echo absent
elif KUBECONFIG="$HOME/$c/auth/kubeconfig" timeout 90 oc get nodes -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null | grep -q '^True$'; then echo ready
else echo partial
fi
PROBE
}

# Prints: absent | partial | ready | busy | unknown
lab_spoke_bastion_state() {
  local cluster="$1" out t live
  for t in 1 2 3 4 5 6 7 8 9 10 11 12; do
    if out=$(ssh -i "${SNO_DIR}/${LAB_BASTION_KEY}.pem" -o StrictHostKeyChecking=no -o ConnectTimeout=15 -o LogLevel=ERROR \
        "ec2-user@${LAB_BASTION_PUBLIC_IP}" "bash -s -- ${cluster}" 2>/dev/null < <(lab_spoke_probe_script)); then
      case "$out" in
        busy|partial|ready) echo "$out"; return 0 ;;
        absent)
          # no metadata on the bastion but a master is alive in AWS: do not install on top of it
          if ! live=$(aws ec2 describe-instances --region "$AWS_REGION" \
              --filters "Name=vpc-id,Values=${LAB_VPC_ID}" "Name=tag:Name,Values=${cluster}-?????-master-*" \
                        "Name=instance-state-name,Values=pending,running,stopping,stopped" \
              --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null); then
            echo unknown
          elif [[ -n "${live//[[:space:]]/}" && "$live" != "None" ]]; then
            echo unknown
          else
            echo absent
          fi
          return 0 ;;
      esac
    fi
    [[ "$t" -lt 12 ]] && sleep 10
  done
  echo unknown
}

lab_rosa_hub_n_sno() {
  cd "$SNO_DIR" || return 1
  local n count i cluster pub priv az ts hub _resume=no _st _go _wsg
  if [[ ! -f "${SNO_DIR}/pull-secret.json" ]]; then
    option_picked "Missing ${SNO_DIR}/pull-secret.json — required for SNO spokes"
    return 1
  fi
  if [[ -f "$LAB_ENV" ]]; then
    local _pending _bak
    # shellcheck disable=SC1091
    lab_source_env
    _st=$(rosa describe cluster -c "${LAB_HUB_CLUSTER:-}" -o json 2>/dev/null | jq -r '.state // empty' || true)
    _pending=$(lab_pending_spokes)
    if [[ "$_st" == "ready" && -n "${LAB_VPC_ID:-}" && "${LAB_SNO_COUNT:-0}" -gt 0 && -z "$_pending" ]]; then
      option_picked_green "Lab già completo: hub ${LAB_HUB_CLUSTER} + ${LAB_SNO_COUNT} SNO. Nulla da fare."
      echo "  Per ricrearlo: Tools → 9 (cleanup), poi menu 6."
      lab_print_access_summary
      return 0
    fi
    if [[ "$_st" == "ready" && -n "${LAB_VPC_ID:-}" ]]; then
      echo ""
      echo "Lab incompleto: hub ${LAB_HUB_CLUSTER} è ready in ${LAB_VPC_ID}."
      echo "  Spoke da completare: $(echo $_pending)"
      printf "Riprendere solo bastion e spoke mancanti? [y/N] "
      read -r _go </dev/tty || _go=n
      if [[ "${_go:-n}" =~ ^[Yy]$ ]]; then
        _resume=yes
        hub="${LAB_HUB_CLUSTER}"
        AWS_REGION="${AWS_REGION:-$(aws configure get region 2>/dev/null)}"
        _wsg=$(_lab_rosa_worker_sg "$LAB_VPC_ID" "$LAB_HUB_CLUSTER")
        [[ -n "$_wsg" && "$_wsg" != "None" ]] && _lab_env_set LAB_ROSA_WORKER_SG "$_wsg"
      fi
    fi
    if [[ "$_resume" != yes ]]; then
      echo ""
      echo "Esiste già un lab in ${LAB_ENV} (hub ${LAB_HUB_CLUSTER:-n/a}, stato: ${_st:-non verificabile})."
      printf "Avviare un NUOVO lab? Le risorse del lab esistente restano in AWS. [y/N] "
      read -r _go </dev/tty || _go=n
      [[ "${_go:-n}" =~ ^[Yy]$ ]] || { echo "Annullato: nulla modificato."; return 0; }
      _bak="${LAB_ENV}.bak-$(date +%y%m%d%H%M%S)"
      cp "$LAB_ENV" "$_bak" || return 1
      echo "  Copia dello stato precedente: ${_bak}"
      unset ${!LAB_SNO_READY_*} LAB_BASTION_INSTANCE_ID LAB_BASTION_EIP_ALLOC_ID LAB_BASTION_PUBLIC_IP \
        LAB_BASTION_SG_ID LAB_BASTION_TOOLS_READY LAB_BASTION_OCP_CLIENT_VERSION LAB_SNO_MASTER_SGS \
        LAB_OWNED_ZONE_IDS LAB_PRIVATE_ZONE_ID LAB_PUBLIC_ZONE_ID
    fi
  fi
  if [[ "$_resume" == yes ]]; then
    # shellcheck disable=SC1091
    lab_source_env
    n="${LAB_SNO_COUNT:-1}"
    if [[ -z "${LAB_PRIVATE_ZONE_ID:-}" ]]; then
      lab_find_or_create_private_dns "$LAB_VPC_ID" "$AWS_REGION" "$LAB_BASE_DOMAIN" || return 1
      lab_record_dns_zones
    fi
  else
  prompt_sno_cluster_count
  n="${SNO_DEPLOY_COUNT:-1}"
  prompt_sno_parallel_deploy
  echo ""
  echo "  Phase 1: ROSA HCP hub (~15 min + install watch)"
  if [[ "${SNO_DEPLOY_PARALLEL:-no}" == "yes" && "$n" -gt 1 ]]; then
    echo "  Phase 2: ${n} SNO in parallelo sul bastion (~40-50 min per batch, max ${SNO_DEPLOY_PARALLEL_MAX})"
  else
    echo "  Phase 2: shared bastion + ${n} SNO install(s) (~40-50 min ciascuno in sequenza)"
  fi
  printf "Proceed? [y/N] "
  read -r _ok </dev/tty || _ok=n
  [[ "${_ok:-}" =~ ^[Yy]$ ]] || return 0

  prompt_lab_openshift_versions_before_install
  prompt_lab_compute_profile_before_install

  ts=$(date +%y%m%d%H%M)
  hub="gm-hub-${ts}"
  CLUSTER_LOG="${SNO_DIR}/${hub}.log"
  touch "$CLUSTER_LOG"

  echo ""
  echo "  >>> Fasi automatiche in corso (log: $CLUSTER_LOG, hub-n-sno-lab.log)"
  echo "  >>> Non serve restare al terminale; al termine vedi il riepilogo accessi."
  echo ""
  stats_emit "install.lab" "phase=attempt" "sno_count=${n}"
  LAB_RETURN_ON_COMPLETE=yes HCP_Public "$hub" || {
    option_picked "ROSA hub install failed — see $CLUSTER_LOG"
    stats_workflow_result "rosa_install" fail "flavor=lab_hcp"
    stats_workflow_result "lab" fail "phase=hub"
    return 1
  }

  AWS_REGION="${AWS_REGION:-$(aws configure get region 2>/dev/null)}"
  LAB_VPC_ID="${VPC_ID_VALUE:-}"
  is_aws_id vpc "$LAB_VPC_ID" || { step_failed "VPC dell'hub non identificata (hub ${hub})"; return 1; }
  LAB_VPC_CIDR=$(aws ec2 describe-vpcs --vpc-ids "$LAB_VPC_ID" --region "$AWS_REGION" \
    --query 'Vpcs[0].CidrBlock' --output text 2>/dev/null) || { step_failed "ec2 describe-vpcs $LAB_VPC_ID"; return 1; }
  LAB_HUB_CLUSTER="$hub"
  LAB_HUB_PRIV_SUBNET="${PRIV_SUB_2a%%,*}"
  LAB_HUB_PUB_SUBNET="${PUBLIC_SUB_2a%%,*}"
  local _wsg
  _wsg="$(_lab_rosa_worker_sg "$LAB_VPC_ID" "$hub")"

  cat > "$LAB_ENV" <<EOF || return 1
# hub-n-sno lab — $(date)
LAB_HUB_CLUSTER=${hub}
LAB_VPC_ID=${LAB_VPC_ID}
LAB_VPC_CIDR=${LAB_VPC_CIDR}
LAB_HUB_PRIV_SUBNET=${LAB_HUB_PRIV_SUBNET}
LAB_HUB_PUB_SUBNET=${LAB_HUB_PUB_SUBNET}
AWS_REGION=${AWS_REGION}
LAB_SNO_COUNT=${n}
LAB_SNO_PREFIX=gm-sno-${ts}
LAB_BASE_DOMAIN=${LAB_BASE_DOMAIN}
LAB_ROSA_WORKER_SG=${_wsg}
LAB_BASTION_TOOLS_READY=no
LAB_SNO_MASTER_SGS=
LAB_ROSA_MACHINE_TYPE=${LAB_ROSA_MACHINE_TYPE:-${DEF_MACHINE_TYPE}}
LAB_SNO_INSTANCE_TYPE=${LAB_SNO_INSTANCE_TYPE:-r6i.xlarge}
LAB_ROSA_OPENSHIFT_VERSION=${LAB_ROSA_OPENSHIFT_VERSION:-}
OPENSHIFT_VERSION=${LAB_OPENSHIFT_VERSION:-}
SNO_RELEASE_IMAGE_OVERRIDE=${SNO_RELEASE_IMAGE_OVERRIDE:-}
EOF

  lab_find_or_create_private_dns "$LAB_VPC_ID" "$AWS_REGION" "$LAB_BASE_DOMAIN" || return 1
  lab_record_dns_zones
  fi

  lab_ensure_shared_bastion || return 1
  # shellcheck disable=SC1091
  lab_source_env

  CLUSTER_LOG="${SNO_DIR}/hub-n-sno-lab.log"
  touch "$CLUSTER_LOG"
  count=0
  local -a _lab_spokes=() _lab_pub=() _lab_priv=() _lab_az=()
  local i cluster pub priv az
  local _state _out _vn
  for ((i = 1; i <= n; i++)); do
    cluster="${LAB_SNO_PREFIX}-${i}"
    echo ""
    echo "========== Spoke $i / $n: $cluster (network) =========="
    if [[ "$_resume" == yes ]] && lab_spoke_is_ready "$cluster"; then
      echo "  già pronto: non toccato"
      count=$((count + 1))
      continue
    fi
    _vn=$(_lab_cluster_varname "$cluster")
    pub=""
    priv=""
    if [[ "$_resume" == yes ]]; then
      pub=$(grep "^LAB_SNO_PUB_${_vn}=" "$LAB_ENV" 2>/dev/null | tail -1 | cut -d= -f2- || true)
      priv=$(grep "^LAB_SNO_PRIV_${_vn}=" "$LAB_ENV" 2>/dev/null | tail -1 | cut -d= -f2- || true)
      if [[ -n "$pub" && -n "$priv" ]]; then
        if ! _out=$(aws ec2 describe-subnets --subnet-ids "$pub" "$priv" --region "$AWS_REGION" 2>&1); then
          [[ "$_out" == *InvalidSubnetID.NotFound* ]] || { option_picked "Subnet di $cluster non verificabili"; return 1; }
          pub=""
        fi
      fi
    fi
    if [[ -z "$pub" || -z "$priv" ]]; then
      New_Subnets_In_VPC "$LAB_VPC_ID" "$LAB_HUB_PRIV_SUBNET" "$LAB_HUB_PUB_SUBNET" || return 1
      pub="$PUBLIC_SUB_2a"
      priv="$PRIV_SUB_2a"
      _lab_env_set "LAB_SNO_PUB_${_vn}" "$pub"
      _lab_env_set "LAB_SNO_PRIV_${_vn}" "$priv"
    else
      echo "  riuso le subnet già create: $pub $priv"
    fi
    az=$(aws ec2 describe-subnets --subnet-ids "$pub" --region "$AWS_REGION" --query 'Subnets[0].AvailabilityZone' --output text) \
      || { step_failed "ec2 describe-subnets $pub"; return 1; }
    lab_write_spoke_sno_env "$cluster" "$pub" "$priv" "$az" || return 1
    if [[ "$_resume" == yes ]]; then
      cp "${SNO_DIR}/sno.env.${cluster}" "${SNO_DIR}/sno.env" || return 1
      _state=$(lab_spoke_bastion_state "$cluster")
      case "$_state" in
        absent) ;;
        ready)
          echo "  già operativo sul bastion: lo registro senza reinstallare"
          if sno_download_from_bastion_for "$cluster" && lab_finalize_spoke_network "$cluster"; then
            _lab_env_set "LAB_SNO_READY_${_vn}" yes
            count=$((count + 1))
          else
            option_picked "  $cluster operativo ma non registrato (credenziali o rete): riprova"
          fi
          continue ;;
        partial)
          printf "  %s: installazione precedente non completata. Reinstallare (distrugge i resti)? [y/N] " "$cluster"
          read -r _go </dev/tty || _go=n
          [[ "${_go:-n}" =~ ^[Yy]$ ]] || { echo "  saltato"; continue; } ;;
        busy) echo "  installazione in corso sul bastion: non ne avvio una seconda"; continue ;;
        *) option_picked "  stato di $cluster non verificabile: non toccato"; continue ;;
      esac
    fi
    _lab_spokes+=("$cluster")
    _lab_pub+=("$pub")
    _lab_priv+=("$priv")
    _lab_az+=("$az")
  done
  if [[ ${#_lab_spokes[@]} -eq 0 ]]; then
    echo "Nessuno spoke da installare."
  elif [[ "${SNO_DEPLOY_PARALLEL:-no}" == "yes" && ${#_lab_spokes[@]} -gt 1 ]]; then
    stats_sno_install_attempt lab "${#_lab_spokes[@]}"
    cp "${SNO_DIR}/sno.env.${_lab_spokes[0]}" "${SNO_DIR}/sno.env" || return 1
    if sno_run_parallel_installs_on_bastion _lab_spokes; then
      for cluster in "${_lab_spokes[@]}"; do
        lab_finalize_spoke_network "$cluster" || return 1
        _lab_env_set "LAB_SNO_READY_$(_lab_cluster_varname "$cluster")" yes
        stats_sno_install_one_ok lab
        count=$((count + 1))
      done
    else
      # record the spokes that did succeed, so a resume does not touch them
      for cluster in "${_lab_spokes[@]}"; do
        if sno_cluster_ready_flag "$cluster" && lab_finalize_spoke_network "$cluster"; then
          _lab_env_set "LAB_SNO_READY_$(_lab_cluster_varname "$cluster")" yes
          count=$((count + 1))
        fi
      done
      stats_complete_sno_install_batch partial "${#_lab_spokes[@]}" "${count:-0}" "phase=spoke_parallel"
      stats_workflow_result "lab" fail "phase=spoke_parallel"
      return 1
    fi
  elif [[ ${#_lab_spokes[@]} -gt 0 ]]; then
    stats_sno_install_attempt lab "${#_lab_spokes[@]}"
    for i in "${!_lab_spokes[@]}"; do
      cluster="${_lab_spokes[$i]}"
      lab_install_one_spoke "$cluster" "${_lab_pub[$i]}" "${_lab_priv[$i]}" "${_lab_az[$i]}" || {
        option_picked "Spoke $cluster failed"
        stats_workflow_result "lab" fail "phase=spoke" "sno_index=$((i + 1))"
        return 1
      }
      count=$((count + 1))
    done
  fi

  lab_print_access_summary
  hub="${hub:-${LAB_HUB_CLUSTER:-}}"
  if [[ "$count" -lt "$n" ]]; then
    option_picked "Lab incompleto: ${count}/${n} SNO pronti. Spoke mancanti: $(echo $(lab_pending_spokes))"
    [[ "$count" -gt 0 ]] && stats_complete_sno_install_batch partial "$n" "$count" || true
    return 1
  fi
  option_picked_green "Lab complete: hub ${hub} + ${count} SNO spoke(s)."
  stats_complete_sno_install_batch ok "$n" "$count" "openshift=${LAB_OPENSHIFT_VERSION:-default}"
  stats_workflow_result "lab" ok "sno_count=${count}" "openshift=${LAB_OPENSHIFT_VERSION:-default}"
}

Lab_Spokes_In_VPC() {
  local vpc="$1"
  aws ec2 describe-instances --region "${AWS_REGION:-us-east-2}" \
    --filters "Name=vpc-id,Values=$vpc" "Name=tag:Name,Values=*master-0" \
              "Name=instance-state-name,Values=running,pending,stopping,stopped" \
    --query 'Reservations[].Instances[].Tags[?Key==`Name`].Value|[0]' --output text 2>/dev/null
}

lab_spoke_still_exists() {
  local cluster="$1" vpc="$2"
  aws ec2 describe-instances --region "$AWS_REGION" \
    --filters "Name=vpc-id,Values=$vpc" "Name=tag:Name,Values=${cluster}*master-0" \
    --query 'Reservations[0].Instances[0].InstanceId' --output text 2>/dev/null
}

lab_remove_api_dns_record() {
  local zone="$1" cluster="$2" domain="$3" ip
  [[ -n "$zone" ]] || return 0
  ip=$(aws route53 list-resource-record-sets --hosted-zone-id "$zone" \
    --query "ResourceRecordSets[?Name=='api.${cluster}.${domain}.']|[0].ResourceRecords[0].Value" \
    --output text 2>/dev/null || true)
  [[ -n "$ip" && "$ip" != "None" ]] || return 0
  aws route53 change-resource-record-sets --hosted-zone-id "$zone" --change-batch "$(cat <<EOJSON
{"Changes":[{"Action":"DELETE","ResourceRecordSet":{"Name":"api.${cluster}.${domain}.","Type":"A","TTL":60,"ResourceRecords":[{"Value":"${ip}"}]}}]}
EOJSON
)" 2>/dev/null || true
}

# Returns 1, keeping metadata, instances, subnets and state, when openshift-install destroy does not succeed
lab_destroy_spoke_cluster() {
  local cluster="$1"
  # shellcheck disable=SC1091
  lab_source_env
  local vpc="${LAB_VPC_ID}" region="${AWS_REGION}" vn inst_dir key dest _rc=0 _bastion_done=no _t sn
  local -a opts=()
  vn=$(_lab_cluster_varname "$cluster")
  inst_dir="${SNO_DIR}/${cluster}"
  echo "==> Destroying SNO spoke $cluster"

  if [[ -n "${LAB_BASTION_INSTANCE_ID:-}" ]] && ! _sno_gone instance "$LAB_BASTION_INSTANCE_ID"; then
    # the bastion exists: it holds metadata.json
    key="${SNO_DIR}/${LAB_BASTION_KEY}.pem"
    [[ -f "$key" ]] || { echo "  ✗ chiave bastion assente: $key — $cluster non toccato" >&2; return 1; }
    sno_ensure_instance_running "$LAB_BASTION_INSTANCE_ID" || { echo "  ✗ bastion non avviabile — $cluster non toccato" >&2; return 1; }
    opts=(-i "$key" -o StrictHostKeyChecking=no -o ConnectTimeout=15 -o ServerAliveInterval=30)
    dest="ec2-user@${LAB_BASTION_PUBLIC_IP:-}"
    for _t in 1 2 3 4 5 6; do
      _rc=0
      ssh "${opts[@]}" "$dest" "test -d ~/${cluster}" || _rc=$?
      [[ "$_rc" -ne 255 || "$_t" -eq 6 ]] && break
      sleep 10
    done
    case "$_rc" in
      0)
        _rc=0
        ssh "${opts[@]}" "$dest" "pgrep -f '[o]penshift-install .*[ =/]${cluster}( |\$)' >/dev/null" || _rc=$?
        [[ "$_rc" -eq 1 ]] || { echo "  ✗ installazione in corso o non verificabile (rc=${_rc}) — $cluster non toccato" >&2; return 1; }
        if ! ssh "${opts[@]}" "$dest" "openshift-install destroy cluster --dir ~/${cluster} --log-level=info"; then
          echo "  ✗ destroy FALLITO per $cluster — metadata e risorse conservati" >&2
          return 1
        fi
        ssh "${opts[@]}" "$dest" "rm -rf ~/${cluster}" || true
        _bastion_done=yes
        ;;
      1) echo "  → ~/${cluster} assente sul bastion" ;;
      *) echo "  ✗ SSH verso il bastion fallita (rc=${_rc}) — $cluster non toccato" >&2; return 1 ;;
    esac
  fi
  if [[ "$_bastion_done" != yes && -f "$inst_dir/metadata.json" ]]; then
    command -v openshift-install &>/dev/null || { echo "  ✗ metadata.json locale ma openshift-install assente — $cluster non toccato" >&2; return 1; }
    openshift-install destroy cluster --dir="$inst_dir" --log-level=info || { echo "  ✗ destroy locale FALLITO per $cluster" >&2; return 1; }
  fi

  local mids
  mids=$(aws ec2 describe-instances --region "$region" \
    --filters "Name=vpc-id,Values=$vpc" "Name=tag:Name,Values=*${cluster}*" \
              "Name=instance-state-name,Values=running,pending,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null || true)
  [[ -n "$mids" ]] && aws ec2 terminate-instances --instance-ids $mids --region "$region" >/dev/null 2>&1 || true

  lab_remove_api_dns_record "${LAB_PRIVATE_ZONE_ID:-}" "$cluster" "${LAB_BASE_DOMAIN:-sno.internal}"

  local pub priv
  pub=$(grep "^LAB_SNO_PUB_${vn}=" "$LAB_ENV" 2>/dev/null | cut -d= -f2- || true)
  priv=$(grep "^LAB_SNO_PRIV_${vn}=" "$LAB_ENV" 2>/dev/null | cut -d= -f2- || true)
  for sn in "$pub" "$priv"; do
    [[ -n "$sn" && "$sn" != "None" ]] && aws ec2 delete-subnet --subnet-id "$sn" --region "$region" 2>/dev/null || true
  done

  rm -rf "$inst_dir"
  sed -i.bak "/^LAB_SNO_API_${vn}=/d;/^LAB_SNO_MASTER_IP_${vn}=/d;/^LAB_SNO_PUB_${vn}=/d;/^LAB_SNO_PRIV_${vn}=/d;/^LAB_SNO_READY_${vn}=/d" "$LAB_ENV" 2>/dev/null || true
  rm -f "${LAB_ENV}.bak"
  echo "  ✓ Spoke $cluster removed"
  return 0
}

lab_destroy_shared_bastion() {
  # shellcheck disable=SC1091
  lab_source_env
  [[ -n "${LAB_BASTION_INSTANCE_ID:-}" ]] || return 0
  echo "==> Removing shared lab bastion"
  aws ec2 terminate-instances --instance-ids "$LAB_BASTION_INSTANCE_ID" --region "$AWS_REGION" 2>/dev/null || true
  aws ec2 wait instance-terminated --instance-ids "$LAB_BASTION_INSTANCE_ID" --region "$AWS_REGION" 2>/dev/null || true
  [[ -n "${LAB_BASTION_EIP_ALLOC_ID:-}" ]] && aws ec2 release-address --allocation-id "$LAB_BASTION_EIP_ALLOC_ID" --region "$AWS_REGION" 2>/dev/null || true
  sleep 3
  [[ -n "${LAB_BASTION_SG_ID:-}" ]] && aws ec2 delete-security-group --group-id "$LAB_BASTION_SG_ID" --region "$AWS_REGION" 2>/dev/null || true
  aws ec2 delete-key-pair --key-name "$LAB_BASTION_KEY" --region "$AWS_REGION" 2>/dev/null || true
  rm -f "${SNO_DIR}/${LAB_BASTION_KEY}.pem"
  sed -i.bak '/^LAB_BASTION_/d' "$LAB_ENV" 2>/dev/null || true
  rm -f "${LAB_ENV}.bak"
  echo "LAB_BASTION_TOOLS_READY=no" >> "$LAB_ENV"
}

lab_delete_rosa_hub() {
  local keep_vpc="${1:-yes}"
  # shellcheck disable=SC1091
  lab_source_env
  local hub="${LAB_HUB_CLUSTER:-}"
  [[ -n "$hub" ]] || return 1
  local CLUSTER_LOG="${SNO_DIR}/${hub}.log"
  if ! rosa describe cluster -c "$hub" &>/dev/null; then
    echo "  ROSA hub $hub not found in OCM"
    return 0
  fi
  echo "==> Deleting ROSA HCP hub $hub (keep VPC: $keep_vpc)"
  rosa describe cluster -c "$hub" > "${SNO_DIR}/${hub}.txt" 2>/dev/null || true
  OIDC_ID=$(grep 'OIDC Endpoint URL' "${SNO_DIR}/${hub}.txt" 2>/dev/null | awk -F/ '{print $NF}' | awk '{print $1}' || true)
  SUBN=$(grep -i "Subnets" "${SNO_DIR}/${hub}.txt" 2>/dev/null | awk -F: '{print $2}' | awk -F, '{print $1}' | xargs || true)
  VPC_ID=$(aws ec2 describe-subnets --subnet-ids "$SUBN" --query 'Subnets[0].VpcId' --output text 2>/dev/null || echo "$LAB_VPC_ID")
  OWN_SUBNETS=$(rosa describe cluster -c "$hub" -o json 2>/dev/null | jq -r '.aws.subnet_ids[]?' || true)
  PREFIX="$hub"
  # Never remove roles and network of a cluster that is still there
  local _urc=0
  Rosa_Uninstall_Cluster "$hub" "$CLUSTER_LOG" || _urc=$?
  if [[ "$_urc" -eq 1 ]]; then
    option_picked "  rosa delete cluster $hub FAILED: roles and VPC untouched. See $CLUSTER_LOG"
    return 1
  elif [[ "$_urc" -ne 0 ]]; then
    option_picked "  Uninstall of $hub not confirmed: roles and VPC untouched. See $CLUSTER_LOG"
    return 1
  fi
  rosa delete operator-roles --prefix "$PREFIX" -m auto -y >> "$CLUSTER_LOG" 2>&1 || true
  [[ -n "$OIDC_ID" ]] && rosa delete oidc-provider --oidc-config-id "$OIDC_ID" -m auto -y >> "$CLUSTER_LOG" 2>&1 || true
  rosa delete account-roles --prefix "$PREFIX" -m auto -y >> "$CLUSTER_LOG" 2>&1 || true
  # The VPC is evaluated only now: the hub needs its NAT GW to uninstall
  SHARED_VPC=yes
  if [[ "$keep_vpc" != "yes" ]]; then
    if rosa describe cluster -c "$hub" &>/dev/null; then
      echo "  Hub $hub still registered: VPC $VPC_ID is not touched"
    elif ! Vpc_Is_In_Use "$hub" "$VPC_ID"; then
      SHARED_VPC=no
    fi
  fi
  if [[ "$SHARED_VPC" == "no" ]]; then
    VPC_ID_VALUE="$VPC_ID"
    Delete_VPC || option_picked "  VPC $VPC_ID not completely deleted (see above)"
  else
    Delete_Cluster_Subnets "$VPC_ID" yes $OWN_SUBNETS
    echo "  VPC $VPC_ID kept (other lab resources may still use it)"
  fi
  sed -i.bak '/^LAB_HUB_CLUSTER=/d;/^LAB_ROSA_WORKER_SG=/d;/^LAB_HUB_PRIV_SUBNET=/d;/^LAB_HUB_PUB_SUBNET=/d' "$LAB_ENV" 2>/dev/null || true
  rm -f "${LAB_ENV}.bak"
  rm -f "${SNO_DIR}/${hub}.txt"
  echo "  ✓ ROSA hub $hub deleted"
}

# Returns 1 (and keeps the lab state) when a spoke cannot be destroyed or the hub is still there
lab_destroy_full() {
  # shellcheck disable=SC1091
  [[ -f "$LAB_ENV" ]] || { option_picked "No ${LAB_ENV}"; return 1; }
  lab_source_env
  local i c _failed=0
  echo "==> Full lab teardown"
  for ((i = 1; i <= ${LAB_SNO_COUNT:-0}; i++)); do
    c="${LAB_SNO_PREFIX}-${i}"
    lab_destroy_spoke_cluster "$c" || _failed=$((_failed + 1))
  done
  if [[ "$_failed" -gt 0 ]]; then
    option_picked "${_failed} SNO spoke non distrutti: bastion, hub e ${LAB_ENV} conservati"
    return 1
  fi
  lab_destroy_shared_bastion || true
  [[ -n "${LAB_HUB_CLUSTER:-}" ]] && rosa describe cluster -c "$LAB_HUB_CLUSTER" &>/dev/null && lab_delete_rosa_hub no || true
  if [[ -n "${LAB_PRIVATE_ZONE_ID:-}" ]]; then
    aws route53 delete-hosted-zone --id "/hostedzone/${LAB_PRIVATE_ZONE_ID}" 2>/dev/null || true
  fi
  if [[ -n "${LAB_HUB_CLUSTER:-}" ]] && rosa describe cluster -c "$LAB_HUB_CLUSTER" &>/dev/null; then
    echo "  Hub ${LAB_HUB_CLUSTER} still present — keeping ${LAB_ENV}"
    return 1
  fi
  rm -f "$LAB_ENV" "${SNO_DIR}/hub-n-sno-lab.log"
  option_picked_green "Lab teardown complete"
  return 0
}

# Returns 1 when the SNO/lab cleanup is incomplete: the caller must then leave ROSA and the VPCs alone.
# No blanket "terminate by tag" here: it would destroy the only copy of metadata.json (bastion)
# and OpenShift clusters this script does not manage.
Delete_All_Sno_And_Lab() {
  echo "==> Phase: SNO / lab"
  if [[ -f "${SNO_DIR}/hub-n-sno-lab.env" ]]; then
    LAB_ENV="${SNO_DIR}/hub-n-sno-lab.env"
    lab_destroy_full || { echo "  ✗ lab teardown incompleto" >&2; return 1; }
  fi
  if [[ -f "${SNO_DIR}/sno.env" ]]; then
    cd "$SNO_DIR" || return 1
    sno_cleanup_all || { echo "  ✗ cleanup SNO incompleto" >&2; return 1; }
  fi
  echo "  SNO/lab phase done"
}

lab_show_cleanup_status() {
  [[ -f "$LAB_ENV" ]] || { echo "  (no active lab — missing $LAB_ENV)"; return; }
  # shellcheck disable=SC1091
  lab_source_env
  echo "  VPC:        ${LAB_VPC_ID:-?}"
  echo "  ROSA hub:   ${LAB_HUB_CLUSTER:-none}"
  echo "  SNO prefix: ${LAB_SNO_PREFIX:-?} x ${LAB_SNO_COUNT:-0}"
  echo "  Bastion:    ${LAB_BASTION_PUBLIC_IP:-none}"
  local i c st
  for i in $(seq 1 "${LAB_SNO_COUNT:-0}"); do
    c="${LAB_SNO_PREFIX}-${i}"
    st=$(lab_spoke_still_exists "$c" "${LAB_VPC_ID}") || st="gone"
    echo "    spoke $i: $c  ($st)"
  done
}

lab_cleanup_menu() {
  cd "$SNO_DIR" || return 1
  if [[ ! -f "$LAB_ENV" ]]; then
    option_picked "No lab state file (${LAB_ENV}). Nothing to clean up."
    return 1
  fi
  local choice
  while true; do
    clear
    ui_menu_init_colors
    printf "${UI_CYAN}LAB cleanup — partial or full${UI_NORM}\n"
    lab_show_cleanup_status
    echo ""
    ui_menu_option_line 1 "Full teardown (all SNO + bastion + ROSA hub + lab state)"
    ui_menu_option_line 2 "ROSA hub only (keep SNO spokes and bastion)"
    ui_menu_option_line 3 "One SNO spoke only"
    ui_menu_option_line 4 "Shared bastion only (fails if any spoke still exists)"
    ui_menu_option_line 5 "All SNO spokes only (keep ROSA + bastion)"
  ui_menu_init_colors
    printf "${UI_CYAN}** ${UI_RED}x${UI_CYAN}) Return${UI_NORM}\n"
    ui_read_menu_choice choice
    case "$choice" in
      1)
        ui_confirm_yes_no "Destroy entire lab (irreversible)? [y/N] " || continue
        lab_destroy_full || true
        return 0
        ;;
      2)
        lab_delete_rosa_hub yes || true
        ;;
      3)
        # shellcheck disable=SC1091
        lab_source_env
        read -r -p "Spoke number [1-${LAB_SNO_COUNT}]: " _n </dev/tty || continue
        [[ "$_n" =~ ^[0-9]+$ ]] && [[ "$_n" -ge 1 ]] && [[ "$_n" -le "${LAB_SNO_COUNT}" ]] || continue
        lab_destroy_spoke_cluster "${LAB_SNO_PREFIX}-${_n}" || true
        ;;
      4)
        # shellcheck disable=SC1091
        lab_source_env
        local rem
        rem=$(Lab_Spokes_In_VPC "$LAB_VPC_ID" | wc -w | tr -d ' ')
        if [[ "${rem:-0}" -gt 0 ]]; then
          option_picked "Cannot remove bastion: $rem SNO spoke(s) still in VPC"
          continue
        fi
        lab_destroy_shared_bastion || true
        ;;
      5)
        # shellcheck disable=SC1091
        lab_source_env
        local i c
        for i in $(seq 1 "${LAB_SNO_COUNT:-0}"); do
          c="${LAB_SNO_PREFIX}-${i}"
          lab_destroy_spoke_cluster "$c" || true
        done
        ;;
      x|X) return 0 ;;
      *) ui_menu_invalid_choice ;;
    esac
    ui_press_enter
  done
}

sub_menu_lab() {
  local o=x
  while true; do
    clear
    echo "$SCRIPT_VERSION — LAB (ROSA HCP hub + N SNO)"
  lab_show_cleanup_status
    echo ""
    ui_menu_option_line 1 "Create new lab (ROSA hub + N SNO)"
    ui_menu_option_line 2 "Cleanup lab (full or partial)"
    ui_menu_init_colors
    printf "${UI_CYAN}** ${UI_RED}x${UI_CYAN}) Main menu${UI_NORM}\n"
    ui_read_menu_choice o
    case "$o" in
      1) CHECK_BILLING_ACC; lab_rosa_hub_n_sno || true; ui_press_enter ;;
      2) lab_cleanup_menu || true ;;
      x|X) return 0 ;;
      *) ui_menu_invalid_choice ;;
    esac
  done
}

sno_cleanup_cluster_only() {
  local target
  cd "$SNO_DIR" || return 1
  [[ -f sno.env ]] || return 1
  target=$(sno_prompt_pick_cluster "destroy OpenShift (bastion/VPC invariati)") || return 1
  ui_confirm_yes_no "Confermi destroy di ${target}? [y/N] " || { option_picked "Annullato"; return 0; }
  if sno_destroy_cluster_install_dir "$target"; then
    echo "  ✓ Destroy completato per ${target} (bastion/VPC invariati)"
  else
    echo "  ✗ Destroy NON completato per ${target}: stato conservato (vedi errori sopra)" >&2
    return 1
  fi
}

sno_cleanup_bastion_only() {
  cd "$SNO_DIR" || return 1
  [[ -f sno.env ]] || return 1
  # shellcheck disable=SC1091
  sno_safe_source_sno_env
  [[ -n "${BASTION_INSTANCE_ID:-}" ]] || { echo "No bastion in sno.env"; return 1; }
  aws ec2 terminate-instances --instance-ids "$BASTION_INSTANCE_ID" --region "$AWS_REGION" 2>/dev/null || true
  aws ec2 wait instance-terminated --instance-ids "$BASTION_INSTANCE_ID" --region "$AWS_REGION" 2>/dev/null || true
  [[ -n "${BASTION_EIP_ALLOC_ID:-}" ]] && aws ec2 release-address --allocation-id "$BASTION_EIP_ALLOC_ID" --region "$AWS_REGION" 2>/dev/null || true
  [[ -n "${BASTION_SG_ID:-}" ]] && aws ec2 delete-security-group --group-id "$BASTION_SG_ID" --region "$AWS_REGION" 2>/dev/null || true
  sed -i.bak '/^BASTION_/d' sno.env 2>/dev/null; rm -f sno.env.bak
  echo "  ✓ Bastion removed (cluster/VPC unchanged)"
}

sno_cleanup_menu() {
  local _c
  cd "$SNO_DIR" || return 1
  sno_scrub_invalid_env_assignments
  sno_safe_source_sno_env 2>/dev/null || true
  echo ""
  ui_menu_init_colors
  printf "${UI_CYAN}SNO cleanup${UI_NORM}\n"
  ui_menu_option_line 1 "Full delete — tutti i cluster noti + bastion + rete da sno.env"
  ui_menu_option_line 2 "Solo cluster OpenShift (bastion/VPC restano)"
  ui_menu_option_line 3 "Solo bastion (cluster/VPC restano)"
  echo ""
  printf "  Active slot CLUSTER_NAME: %s\n" "${CLUSTER_NAME:-n/a}"
  [[ -n "${SNO_READY_CLUSTERS:-}" ]] && printf "  SNO_READY_CLUSTERS: %s\n" "${SNO_READY_CLUSTERS}"
  ui_read_menu_choice _c
  case "$_c" in
    1) sno_cleanup_all || true ;;
    2) sno_cleanup_cluster_only || true ;;
    3) sno_cleanup_bastion_only || true ;;
    x|X) option_picked "Annullato" ;;
    *) ui_menu_invalid_choice ;;
  esac
}

sno_show_state_and_confirm() {
  local action="$1" warning="${2:-}"
  echo ""; echo "====== SNO current state ======"
  sno_show_status
  echo "==============================="
  [[ -n "$warning" ]] && option_picked "$warning"
  if [[ "${SNO_UNATTENDED:-}" == yes ]]; then
    echo "Action: $action — SNO_UNATTENDED=yes (auto proceed)"
    return 0
  fi
  printf "Action: %s — Proceed? " "$action"
  ui_confirm_yes_no "[y/N] "
}

# Default parallelo per batch unattended (override: SNO_DEPLOY_PARALLEL=no)
sno_unattended_apply_parallel_defaults() {
  local n="${SNO_DEPLOY_COUNT:-2}"
  if [[ -z "${SNO_DEPLOY_PARALLEL:-}" ]]; then
    if [[ "$n" -gt 1 ]]; then
      export SNO_DEPLOY_PARALLEL=yes
      export SNO_DEPLOY_PARALLEL_MAX="${SNO_DEPLOY_PARALLEL_MAX:-$n}"
    else
      export SNO_DEPLOY_PARALLEL=no
      export SNO_DEPLOY_PARALLEL_MAX=1
    fi
  fi
  if [[ "${SNO_DEPLOY_PARALLEL:-no}" == yes && "$n" -gt 1 ]]; then
    export SNO_DEPLOY_PARALLEL_MAX="${SNO_DEPLOY_PARALLEL_MAX:-2}"
    if [[ "$SNO_DEPLOY_PARALLEL_MAX" -gt "$n" ]]; then
      export SNO_DEPLOY_PARALLEL_MAX="$n"
    fi
  fi
  return 0
}

# 2× openshift-install sul bastion: t3.* è stretto → m7i.xlarge (stop/modify/start). Skippa: SNO_BASTION_UPGRADE_PARALLEL=no
sno_ensure_bastion_parallel_headroom() {
  [[ "${SNO_DEPLOY_PARALLEL:-no}" != yes ]] && return 0
  [[ "${SNO_DEPLOY_PARALLEL_MAX:-1}" -lt 2 ]] && return 0
  [[ "${SNO_BASTION_UPGRADE_PARALLEL:-yes}" == no ]] && return 0
  sno_safe_source_sno_env
  [[ -n "${BASTION_INSTANCE_ID:-}" ]] || return 0
  local cur want=m7i.xlarge
  cur=$(aws ec2 describe-instances --instance-ids "$BASTION_INSTANCE_ID" --region "$AWS_REGION" \
    --query 'Reservations[0].Instances[0].InstanceType' --output text 2>/dev/null || echo unknown)
  [[ "$cur" == "$want" ]] && return 0
  case "$cur" in
    t3.*|t2.*|t3a.*)
      # P15: stop/start ucciderebbe un openshift-install in corso sul bastion
      local _bst
      _bst=$(aws ec2 describe-instances --instance-ids "$BASTION_INSTANCE_ID" --region "$AWS_REGION" \
            --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null) || _bst=""
      if [[ -z "$_bst" || "$_bst" == "None" ]]; then
        sno_log_step "bastion resize SKIP: stato del bastion non verificabile"
        return 0
      fi
      if [[ "$_bst" == "running" ]]; then
        local _busy
        _busy=$(ssh $(sno_bastion_ssh_opts) "ec2-user@${BASTION_PUBLIC_IP}" "pgrep -f '[o]penshift-install' >/dev/null 2>&1 && echo yes || echo no" 2>/dev/null || echo unknown)
        if [[ "$_busy" != "no" ]]; then
          sno_log_step "bastion resize SKIP: openshift-install in corso o bastion non verificabile (${_busy}) — install non interrotta"
          return 0
        fi
      fi
      sno_log_step "bastion resize ${cur} -> ${want} (parallel IPI)"
      aws ec2 stop-instances --instance-ids "$BASTION_INSTANCE_ID" --region "$AWS_REGION" >/dev/null \
        || { step_failed "ec2 stop-instances (resize bastion)"; return 1; }
      aws ec2 wait instance-stopped --instance-ids "$BASTION_INSTANCE_ID" --region "$AWS_REGION" \
        || { step_failed "ec2 wait instance-stopped (resize bastion)"; return 1; }
      # a failed resize is not fatal: the bastion must be started again either way
      aws ec2 modify-instance-attribute --instance-id "$BASTION_INSTANCE_ID" \
        --instance-type "{\"Value\": \"${want}\"}" --region "$AWS_REGION" \
        || option_picked "Resize del bastion fallito: riparto con il tipo ${cur}" >&2
      aws ec2 start-instances --instance-ids "$BASTION_INSTANCE_ID" --region "$AWS_REGION" >/dev/null \
        || { step_failed "ec2 start-instances (resize bastion)"; return 1; }
      aws ec2 wait instance-running --instance-ids "$BASTION_INSTANCE_ID" --region "$AWS_REGION" \
        || { step_failed "ec2 wait instance-running (resize bastion)"; return 1; }
      sno_ensure_bastion_ready || return 1
      ;;
    *)
      sno_log_step "bastion ${cur}: nessun resize (export SNO_BASTION_UPGRADE_PARALLEL=no per saltare)"
      ;;
  esac
}

# Deploy batch senza menu (ROSA intoccabile): richiede sno.env + pull-secret
sno_unattended_full_deploy() {
  # Override espliciti dalla shell: sno.env non deve vincere (vengono riapplicati dopo il source)
  local _ov_par_set=no _ov_cnt_set=no _ov_ver_set=no _ov_par="" _ov_cnt="" _ov_ver=""
  [[ -n "${SNO_DEPLOY_PARALLEL+x}" ]] && { _ov_par_set=yes; _ov_par="$SNO_DEPLOY_PARALLEL"; }
  [[ -n "${SNO_DEPLOY_COUNT+x}" ]] && { _ov_cnt_set=yes; _ov_cnt="$SNO_DEPLOY_COUNT"; }
  [[ -n "${OPENSHIFT_VERSION+x}" ]] && { _ov_ver_set=yes; _ov_ver="$OPENSHIFT_VERSION"; }
  cd "$SNO_DIR" || return 1
  sno_require_env || return 1
  sno_require_bastion_key || return 1
  sno_scrub_invalid_env_assignments
  sno_safe_source_sno_env
  [[ "$_ov_par_set" == yes ]] && SNO_DEPLOY_PARALLEL="$_ov_par"
  [[ "$_ov_cnt_set" == yes ]] && SNO_DEPLOY_COUNT="$_ov_cnt"
  if [[ "$_ov_ver_set" == yes ]]; then
    # immagine release del file riferita a un'altra versione: va rigenerata da sno_persist_version_to_env
    [[ "${SNO_RELEASE_IMAGE_OVERRIDE:-}" == *":${_ov_ver}-"* ]] || unset SNO_RELEASE_IMAGE_OVERRIDE
    OPENSHIFT_VERSION="$_ov_ver"
  fi
  export SNO_DEPLOY_COUNT="${SNO_DEPLOY_COUNT:-2}"
  export OPENSHIFT_VERSION="${OPENSHIFT_VERSION:-4.22.12}"
  export SNO_INSTANCE_TYPE="${SNO_INSTANCE_TYPE:-r6i.xlarge}"
  sno_unattended_apply_parallel_defaults
  sno_env_set_key SNO_DEPLOY_COUNT "$SNO_DEPLOY_COUNT"
  sno_env_set_key SNO_INSTANCE_TYPE "$SNO_INSTANCE_TYPE"
  sno_env_set_key SNO_DEPLOY_PARALLEL "${SNO_DEPLOY_PARALLEL:-no}"
  sno_env_set_key SNO_DEPLOY_PARALLEL_MAX "${SNO_DEPLOY_PARALLEL_MAX:-1}"
  export CLUSTER_OPENSHIFT_VERSION="${OPENSHIFT_VERSION}"
  sno_persist_version_to_env
  local _base _slot1
  _base="$(_sno_batch_base_name "${CLUSTER_NAME}")"
  if [[ "$SNO_DEPLOY_COUNT" -gt 1 ]]; then
    _slot1="${_base}-1"
    sno_env_set_key CLUSTER_NAME "$_slot1"
    sno_safe_source_sno_env
  fi
  sno_ensure_subnet_templates_in_env
  if [[ "${SNO_DEPLOY_PARALLEL:-no}" == yes && "${SNO_DEPLOY_COUNT:-1}" -gt 1 ]]; then
    sno_log_step "Unattended: ${SNO_DEPLOY_COUNT} SNO parallel max=${SNO_DEPLOY_PARALLEL_MAX} OCP=${OPENSHIFT_VERSION} (~45 min batch vs ~90 sequential)"
  else
    sno_log_step "Unattended: ${SNO_DEPLOY_COUNT} SNO sequential OCP=${OPENSHIFT_VERSION}"
  fi
  sno_ensure_bastion_parallel_headroom
  sno_create_bastion_and_deploy
}

# Attende kubeconfig per tutti gli slot (per automation / CI)
sno_wait_clusters_ready() {
  local timeout="${1:-5400}" elapsed=0 _n _base _j _want
  cd "$SNO_DIR" || return 1
  sno_safe_source_sno_env
  _n="${SNO_DEPLOY_COUNT:-2}"
  _base="$(_sno_batch_base_name "${CLUSTER_NAME}")"
  while [[ "$elapsed" -lt "$timeout" ]]; do
    local _ok=0
    for _j in $(seq 1 "$_n"); do
      _want="${_base}-${_j}"
      [[ "$_n" -eq 1 ]] && _want="${CLUSTER_NAME}"
      if [[ -f "${SNO_DIR}/${_want}/auth/kubeconfig" ]]; then
        _ok=$((_ok + 1))
      fi
    done
  if [[ "$_ok" -eq "$_n" ]]; then
      echo "sno-wait: ${_ok}/${_n} kubeconfig on laptop"
      return 0
    fi
    sleep 60
    elapsed=$((elapsed + 60))
    echo "sno-wait: ${_ok}/${_n} ready (${elapsed}s)"
  done
  echo "sno-wait: timeout after ${timeout}s"
  return 1
}

sno_choose_instance_type() {
  local _c
  echo ""
  ui_menu_init_colors
  printf "${UI_CYAN}SNO instance type${UI_NORM}\n"
  ui_menu_option_line 1 "r6i.xlarge (default, 4 vCPU / 32 GiB)"
  ui_menu_option_line 2 "m6i.2xlarge (8 vCPU / 32 GiB)"
  ui_menu_option_line 3 "g5.2xlarge (GPU, 8 vCPU / 32 GiB)"
  ui_menu_option_line 4 "m7i.xlarge (4 vCPU / 16 GiB)"
  ui_read_menu_choice _c
  local itype="r6i.xlarge"
  [[ "$_c" == "2" ]] && itype="m6i.2xlarge"
  [[ "$_c" == "3" ]] && itype="g5.2xlarge"
  [[ "$_c" == "4" ]] && itype="m7i.xlarge"
  if grep -q "^SNO_INSTANCE_TYPE=" "${SNO_DIR}/sno.env" 2>/dev/null; then
    sed -i.bak "s|^SNO_INSTANCE_TYPE=.*|SNO_INSTANCE_TYPE=${itype}|" "${SNO_DIR}/sno.env" && rm -f "${SNO_DIR}/sno.env.bak"
  elif [[ -f "${SNO_DIR}/sno.env" ]]; then
    echo "SNO_INSTANCE_TYPE=${itype}" >> "${SNO_DIR}/sno.env"
  fi
  echo "Selected: $itype"
}

sno_cluster_ready_flag() {
  local cname="$1" _vn
  _vn=$(_sno_env_varname "$cname")
  grep -q "^SNO_READY_${_vn}=yes" "${SNO_DIR}/sno.env" 2>/dev/null
}

sno_print_one_cluster_info() {
  local cname="$1" _tags="" _vn _aws
  local kc="${SNO_DIR}/${cname}/auth/kubeconfig"
  _tags=""
  [[ "$cname" == "${CLUSTER_NAME:-}" ]] && _tags="slot attivo in sno.env"
  if sno_cluster_ready_flag "$cname"; then
    _tags="${_tags:+${_tags}; }marcato SNO_READY"
  fi
  _aws=$(sno_aws_master_summary "$cname" "${AWS_REGION:-}")
  echo ""
  echo "--- ${cname}${_tags:+  (${_tags})} ---"
  echo "  Domain: ${BASE_DOMAIN:-}  Region: ${AWS_REGION:-}"
  [[ "$_aws" != "no-master" ]] && echo "  AWS: ${_aws}" || echo "  AWS: nessun master (destroy / non deployato / terminato)"
  if [[ -f "$kc" ]]; then
  if [[ "$_aws" == "no-master" ]]; then
      echo "  ATTENZIONE: kubeconfig sul laptop ma nessun master in AWS — credenziali probabilmente obsolete"
    fi
    KUBECONFIG="$kc" oc get nodes 2>/dev/null || echo "  (oc da laptop: API solo via bastion/VPC)"
    if [[ -f "${SNO_DIR}/${cname}/auth/kubeadmin-password" ]]; then
      if [[ "${SNO_SHOW_KUBEADMIN:-}" == yes ]]; then
        echo "  kubeadmin: $(cat "${SNO_DIR}/${cname}/auth/kubeadmin-password")"
      else
        echo "  kubeadmin: (nascosta; SNO_SHOW_KUBEADMIN=yes per mostrarla, o: cat ${SNO_DIR}/${cname}/auth/kubeadmin-password)"
      fi
    fi
    echo "  KUBECONFIG: $kc"
    echo "  Bastion: export KUBECONFIG=~/${cname}/auth/kubeconfig && oc get nodes"
    if [[ "${SNO_PUBLISH:-}" == External ]]; then
      echo "  Ingress pubblico (default): https://console-openshift-console.apps.${cname}.${BASE_DOMAIN}"
    fi
    if [[ "${SNO_PUBLIC_INGRESS:-no}" == yes && -n "${SNO_PUBLIC_INGRESS_DOMAIN:-}" ]]; then
      echo "  Secondo ingress: https://<app>.apps.${cname}.${SNO_PUBLIC_INGRESS_DOMAIN}"
    fi
  else
    echo "  (no kubeconfig on laptop — in corso o menu 3/4 / sno-sync-credentials)"
  fi
}

sno_get_cluster_info() {
  cd "$SNO_DIR" || return 1
  [[ -f sno.env ]] || { echo "sno.env not found"; return 0; }
  sno_safe_source_sno_env
  local bkn ready c
  bkn="$(sno_bastion_key_name)"
  echo "Active CLUSTER_NAME: ${CLUSTER_NAME:-}  (ultimo slot usato da deploy; il batch può avere più cluster)"
  [[ -n "${SNO_DEPLOY_COUNT:-}" && "${SNO_DEPLOY_COUNT:-1}" -gt 1 ]] && \
    echo "Batch SNO_DEPLOY_COUNT: ${SNO_DEPLOY_COUNT}"
  [[ -n "${SNO_READY_CLUSTERS:-}" ]] && echo "SNO_READY_CLUSTERS: ${SNO_READY_CLUSTERS}"
  [[ -n "${BASTION_PUBLIC_IP:-}" ]] && {
    echo ""
    echo "====== Accesso ======"
    echo "Bastion (jump host):"
    echo "  ssh -i ${SNO_DIR}/${bkn}.pem ec2-user@${BASTION_PUBLIC_IP}"
    echo "SNO su bastion (oc, API privata):"
    echo "  export KUBECONFIG=~/<cluster>/auth/kubeconfig"
    echo "  oc get nodes"
    echo "  (no oc login finché l'install non è completa — vedi .openshift_install.log)"
    echo "Laptop:"
    echo "  export KUBECONFIG=${SNO_DIR}/<cluster>/auth/kubeconfig"
    echo "  (API raggiungibile solo da VPN/bastion/SSM; per test usare bastion)"
  }
  local -a _disp=()
  while IFS= read -r c; do
    [[ -n "$c" ]] && _disp+=("$c")
  done < <(sno_cluster_names_for_display)
  if [[ ${#_disp[@]} -eq 0 ]]; then
    sno_print_one_cluster_info "${CLUSTER_NAME}"
  else
    for c in "${_disp[@]}"; do
      sno_print_one_cluster_info "$c"
    done
  fi
}

sno_upload_to_bastion() {
  cd "$SNO_DIR" || return 1
  sno_scrub_invalid_env_assignments
  # shellcheck disable=SC1091
  sno_safe_source_sno_env
  sno_persist_version_to_env
  sno_safe_source_sno_env
  : "${CLUSTER_NAME:?}"; : "${BASTION_PUBLIC_IP:?}"
  local bkn BASTION_KEY SSH_OPTS DEST
  bkn="$(sno_bastion_key_name)"
  BASTION_KEY="${SNO_DIR}/${bkn}.pem"
  [[ -f "$BASTION_KEY" ]] || { option_picked "Bastion key missing: $BASTION_KEY"; return 1; }
  SSH_OPTS=$(sno_bastion_ssh_opts)
  DEST="ec2-user@${BASTION_PUBLIC_IP}"
  local elapsed=0
  until ssh $SSH_OPTS "$DEST" "true" 2>/dev/null; do
    [[ $elapsed -ge 120 ]] && { option_picked "SSH timeout on bastion"; return 1; }
    sleep 5; elapsed=$((elapsed+5))
  done
  if [[ ! -f "${SNO_DIR}/pull-secret.json" ]]; then
    option_picked "Missing ${SNO_DIR}/pull-secret.json on laptop — cannot upload to bastion"
    return 1
  fi
  scp $SSH_OPTS "${SNO_DIR}/sno.env" "${SNO_DIR}/pull-secret.json" \
    "${ROSA_SCRIPT_SELF}" \
    "$DEST:~/" || { step_failed "scp verso il bastion"; return 1; }
  ssh $SSH_OPTS "$DEST" "chmod +x ~/$(basename "${ROSA_SCRIPT_SELF}")" || { step_failed "ssh chmod sul bastion"; return 1; }
  ssh $SSH_OPTS "$DEST" "test -f ~/pull-secret.json && test -f ~/sno.env" || {
    option_picked "Upload verification failed on bastion (pull-secret.json or sno.env missing)"
    return 1
  }
  ssh $SSH_OPTS "$DEST" "grep -q '^SNO_CLUSTER_' ~/sno.env 2>/dev/null && sed -i.bak '/^SNO_CLUSTER_/d' ~/sno.env && rm -f ~/sno.env.bak || true"
  ssh $SSH_OPTS "$DEST" "mkdir -p ~/.aws && chmod 700 ~/.aws" || { step_failed "ssh mkdir ~/.aws sul bastion"; return 1; }
  local _awsf
  for _awsf in credentials config; do
    [[ -f "$HOME/.aws/${_awsf}" ]] || continue
    scp $SSH_OPTS "$HOME/.aws/${_awsf}" "$DEST:~/.aws/" || { step_failed "scp ~/.aws/${_awsf}"; return 1; }
  done
  echo "✓ Files uploaded to bastion"
}

sno_download_from_bastion() {
  cd "$SNO_DIR" || return 1
  sno_safe_source_sno_env
  local bkn BASTION_KEY SSH_OPTS DEST
  bkn="$(sno_bastion_key_name)"
  BASTION_KEY="${SNO_DIR}/${bkn}.pem" AUTH
  SSH_OPTS="-i ${BASTION_KEY} -o StrictHostKeyChecking=no -o ConnectTimeout=10"
  DEST="ec2-user@${BASTION_PUBLIC_IP}"
  AUTH="${SNO_DIR}/${CLUSTER_NAME}/auth"
  mkdir -p "$AUTH"
  if ! ssh $SSH_OPTS "$DEST" "test -f ~/${CLUSTER_NAME}/auth/kubeconfig"; then
    option_picked "kubeconfig not on bastion — cluster install did not finish or failed"
    echo "  On bastion: tail -f ~/${CLUSTER_NAME}/.openshift_install.log"
    return 1
  fi
  scp $SSH_OPTS "${DEST}:~/${CLUSTER_NAME}/auth/kubeconfig" "$AUTH/"
  scp $SSH_OPTS "${DEST}:~/${CLUSTER_NAME}/auth/kubeadmin-password" "$AUTH/"
  echo "✓ Credentials in $AUTH"
}

# Menu 4: completa un altro spoke/cluster con lo stesso naming gm-sno-* (sno.env su bastion aggiornato)
sno_add_cluster_via_bastion() {
  cd "$SNO_DIR" || return 1
  sno_safe_source_sno_env
  : "${BASTION_PUBLIC_IP:?}"
  : "${CLUSTER_NAME:?}"
  echo ""
  echo "==> Deploy cluster ${CLUSTER_NAME} on bastion (~40-45 min)"
  echo "    (subnets/VPC da sno.env — per un nuovo slot usa menu 3 con conteggio N)"
  if ! sno_deploy_one_cluster_via_bastion "$CLUSTER_NAME"; then
    option_picked "SNO install failed for ${CLUSTER_NAME}"
    return 1
  fi
  sno_mark_cluster_ready "$CLUSTER_NAME" || return 1
  option_picked_green "Cluster ${CLUSTER_NAME} ready — kubeconfig in ${SNO_DIR}/${CLUSTER_NAME}/auth"
  return 0
}

sub_menu_sno() {
  local sopt=x
  while true; do
    clear
    echo "$SCRIPT_VERSION — SNO on AWS (embedded)"
    printf "
[36m**************************************************************[m
"
    printf "[36m*     Single Node OpenShift (SNO) on AWS — unified script      *[m
"
    printf "[36m**************************************************************[m
"
    printf "[36m** [33m1[36m) Check prerequisites[m
"
    printf "[36m** [33m2[36m) Define SNO Network: new VPC or reuse existing (ROSA)[m
"
    printf "[36m** [33m3[36m) Deploy SNO (1-5); parallelo ~45min batch / sequenziale ~45min ciascuno[m
"
    printf "[36m** [33m4[36m) Deploy altro cluster (sno.env: CLUSTER_NAME, es. -2)[m
"
    printf "[36m** [33m5[36m) Cluster information[m
"
    printf "[36m** [33m6[36m) Cleanup / delete all SNO resources[m
"
    printf "[36m** [33m7[36m) Troubleshoot[m
"
    printf "[36m** [33m8[36m) Clear failed install (retry)[m
"
    printf "[36m** [33m9[36m) Add a second ingress later (extra router)[m
"
    sno_show_status
    ui_menu_init_colors
    printf "\n${UI_CYAN}** ${UI_RED}x${UI_CYAN}) Main ROSA menu${UI_NORM}\n"
    ui_read_menu_choice sopt
    case "$sopt" in
      1) clear; sno_check_prerequisites || true; ui_press_enter ;;
      2) clear; sno_show_state_and_confirm "Setup SNO network (new VPC or reuse ROSA/existing VPC)" && sno_setup_network || true
         ui_press_enter ;;
      3) clear
         if ! sno_require_env; then
           ui_press_enter
         elif sno_show_state_and_confirm "Full SNO deploy via bastion (~40-50 min each)"; then
           prompt_sno_cluster_count
           prompt_sno_parallel_deploy
           prompt_openshift_version_optional "SNO" yes sno
           sno_persist_version_to_env
           sno_choose_instance_type
           if ! sno_prompt_public_ingress; then
             ui_press_enter
           else
             sno_scrub_invalid_env_assignments
             sno_create_bastion_and_deploy || true
             ui_press_enter
           fi
         else
           ui_press_enter
         fi
         ;;
      4) clear
         if ! sno_require_env; then
           ui_press_enter
         elif ! sno_require_bastion_key; then
           ui_press_enter
         elif ! sno_ensure_bastion_ready_if_exists; then
           option_picked "Bastion not ready — verifica BASTION_INSTANCE_ID in sno.env"
           ui_press_enter
         elif sno_show_state_and_confirm "Add another SNO cluster (runs on bastion)"; then
           prompt_openshift_version_optional "SNO (additional cluster)" yes sno
           sno_persist_version_to_env
           if sno_prompt_public_ingress; then
             sno_add_cluster_via_bastion || true
           fi
         else
           ui_press_enter
         fi
         ;;
      5) clear; sno_get_cluster_info; ui_press_enter ;;
      6) clear
         if sno_show_state_and_confirm "SNO cleanup (full or partial)" "WARNING: irreversible if you choose full delete."; then
           sno_cleanup_menu
         fi
         ui_press_enter ;;
      7) clear; sno_troubleshoot || true; ui_press_enter ;;
      8) clear; sno_clear_failed || true; ui_press_enter ;;
      9) clear; sno_menu_public_ingress || true; ui_press_enter ;;
      x|X) return 0 ;;
      *) ui_menu_invalid_choice ;;
    esac
  done
}

# SNO network on an existing VPC (e.g. shared with ROSA HCP)
sno_list_rosa_vpc_hints() {
  command -v rosa &>/dev/null || return 0
  local c vpc sub
  echo "ROSA clusters in this account (VPC via worker subnet):"
  while read -r c; do
    [ -z "$c" ] && continue
    sub=$(rosa describe cluster -c "$c" -o json 2>/dev/null | jq -r '.aws.subnet_ids[0] // empty' || true)
  [ -z "$sub" ] && continue
    vpc=$(aws ec2 describe-subnets --subnet-ids "$sub" --query 'Subnets[0].VpcId' --output text 2>/dev/null || true)
    echo "  cluster=$c  vpc=$vpc  subnet=$sub"
  done < <(rosa list clusters 2>/dev/null | awk 'NR>1 && $1 !~ /^(ID|WARN)/ {print $1}' || true)
  echo ""
}

sno_create_route53_zones() {
  local _vpc="$1" _region="$2" _domain="$3"
  echo "==> Creating Route53 hosted zones for ${_domain}"
  PUBLIC_HOSTED_ZONE_ID=$(aws route53 create-hosted-zone \
    --name "$_domain" \
    --caller-reference "$(date +%s)-public" \
    --hosted-zone-config Comment="Public zone for OpenShift SNO",PrivateZone=false \
    --query 'HostedZone.Id' --output text | cut -d'/' -f3) || PUBLIC_HOSTED_ZONE_ID=""
  [[ -n "$PUBLIC_HOSTED_ZONE_ID" && "$PUBLIC_HOSTED_ZONE_ID" != "None" ]] \
    || { step_failed "route53 create-hosted-zone (public ${_domain})"; return 1; }
  PRIVATE_HOSTED_ZONE_ID=$(aws route53 create-hosted-zone \
    --name "$_domain" \
    --vpc VPCRegion="$_region",VPCId="$_vpc" \
    --caller-reference "$(date +%s)-private" \
    --hosted-zone-config Comment="Private zone for OpenShift SNO",PrivateZone=true \
    --query 'HostedZone.Id' --output text | cut -d'/' -f3) || PRIVATE_HOSTED_ZONE_ID=""
  if [[ -z "$PRIVATE_HOSTED_ZONE_ID" || "$PRIVATE_HOSTED_ZONE_ID" == "None" ]]; then
    # the public zone was created a moment ago and is still empty: remove it instead of orphaning it
    aws route53 delete-hosted-zone --id "$PUBLIC_HOSTED_ZONE_ID" >/dev/null 2>&1 \
      || option_picked "Public zone ${PUBLIC_HOSTED_ZONE_ID} not removed: delete it in Route 53" >&2
    step_failed "route53 create-hosted-zone (private ${_domain})"
    return 1
  fi
  HOSTED_ZONE_ID="$PUBLIC_HOSTED_ZONE_ID"
  SNO_OWNED_ZONE_IDS="$PUBLIC_HOSTED_ZONE_ID $PRIVATE_HOSTED_ZONE_ID"
  echo "  Public zone: $PUBLIC_HOSTED_ZONE_ID"
  echo "  Private zone: $PRIVATE_HOSTED_ZONE_ID"
}

sno_adopt_existing_vpc() {
  umask 077
  cd "$SNO_DIR" || return 1
  local OUT="${SNO_DIR}/sno.env"
  AWS_REGION="${AWS_REGION:-$(aws configure get region 2>/dev/null || echo us-east-2)}"
  CLUSTER_NAME="${SNO_CLUSTER_NAME:-gm-sno-$(date +%y%m%d%H%M)}"
  BASE_DOMAIN="${SNO_BASE_DOMAIN:-sno.internal}"
  local VPC_LIST VPC_N CHOICE PICKED PRIV PUB VPC_ID VPC_CIDR AZ SUB_MODE

  sno_list_rosa_vpc_hints
  VPC_LIST=$(aws ec2 describe-vpcs --region "$AWS_REGION" --filters Name=isDefault,Values=false \
    --query 'Vpcs[].[VpcId,CidrBlock,Tags[?Key==`Name`]|[0].Value]' --output text 2>/dev/null | tr -d '\r' || true)
  [ -z "$VPC_LIST" ] && { option_picked "No VPCs found in $AWS_REGION"; return 1; }

  echo "Existing VPCs:"
  VPC_N=0
  while IFS=$'\t' read -r _id _cidr _name; do
    VPC_N=$((VPC_N+1))
    echo "  $VPC_N) $_id  $_cidr  ${_name:--}"
  done <<< "$VPC_LIST"

  while true; do
    read -r -p "Select VPC number (Enter to cancel): " CHOICE </dev/tty || return 1
    [ -z "$CHOICE" ] && return 1
    [[ "$CHOICE" =~ ^[0-9]+$ ]] && [ "$CHOICE" -ge 1 ] && [ "$CHOICE" -le "$VPC_N" ] && break
    echo "Invalid choice"
  done
  PICKED=$(echo "$VPC_LIST" | sed -n "${CHOICE}p" | awk '{print $1}')
  VPC_ID="$PICKED"
  VPC_CIDR=$(aws ec2 describe-vpcs --vpc-ids "$VPC_ID" --region "$AWS_REGION" \
    --query 'Vpcs[0].CidrBlock' --output text 2>/dev/null) || { step_failed "ec2 describe-vpcs $VPC_ID"; return 1; }

  aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-support --region "$AWS_REGION" || { step_failed "ec2 modify-vpc-attribute $VPC_ID"; return 1; }
  aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-hostnames --region "$AWS_REGION" || { step_failed "ec2 modify-vpc-attribute $VPC_ID"; return 1; }

  PRIV=$(aws ec2 describe-subnets --region "$AWS_REGION" --filters Name=vpc-id,Values="$VPC_ID" \
    Name=tag:kubernetes.io/role/internal-elb,Values=1 \
    --query 'Subnets[0].SubnetId' --output text 2>/dev/null || true)
  PUB=$(aws ec2 describe-subnets --region "$AWS_REGION" --filters Name=vpc-id,Values="$VPC_ID" \
    Name=tag:kubernetes.io/role/elb,Values=1 \
    --query 'Subnets[0].SubnetId' --output text 2>/dev/null || true)

  if [ -z "$PRIV" ] || [ "$PRIV" = "None" ] || [ -z "$PUB" ] || [ "$PUB" = "None" ]; then
    option_picked "VPC $VPC_ID has no subnets tagged for OpenShift (kubernetes.io/role/elb / internal-elb)."
    return 1
  fi

  echo ""
  echo "Subnet strategy for SNO in VPC $VPC_ID:"
  echo "  1) Reuse existing OpenShift-tagged subnets (typical ROSA VPC)"
  echo "  2) Create dedicated /24 public+private pair in this VPC (isolated from ROSA subnets)"
  read -r -p "Choose [1/2] (default 2): " SUB_MODE </dev/tty || SUB_MODE=2
  SUB_MODE=${SUB_MODE:-2}

  if [[ -f "$OUT" ]]; then
    echo ""; read -r -p "sno.env exists — overwrite for shared VPC setup? [y/N] " _ow </dev/tty || _ow=n
    [[ "${_ow:-}" =~ ^[Yy]$ ]] || return 1
  fi

  if [ "$SUB_MODE" = "2" ]; then
    CLUSTER_LOG="${SNO_DIR}/sno-network.log"
    touch "$CLUSTER_LOG"
    New_Subnets_In_VPC "$VPC_ID" "$PRIV" "$PUB" || return 1
    PUBLIC_SUBNET_ID=$PUBLIC_SUB_2a
    PRIVATE_SUBNET_ID=$PRIV_SUB_2a
    SNO_CREATED_SUBNETS=yes
  else
    PUBLIC_SUBNET_ID=$PUB
    PRIVATE_SUBNET_ID=$PRIV
    SNO_CREATED_SUBNETS=no
  fi

  AZ=$(aws ec2 describe-subnets --subnet-ids "$PUBLIC_SUBNET_ID" --region "$AWS_REGION" \
    --query 'Subnets[0].AvailabilityZone' --output text) || { step_failed "ec2 describe-subnets $PUBLIC_SUBNET_ID"; return 1; }

  # subnets first: if the DNS zones fail, menu 7→6 can still remove what was created
  cat > "$OUT" <<EOF || return 1
# Generated $(date) — adopted existing VPC
AWS_REGION=$AWS_REGION
CLUSTER_NAME=$CLUSTER_NAME
BASE_DOMAIN=$BASE_DOMAIN
SNO_VPC_REUSED=yes
SNO_CREATED_SUBNETS=${SNO_CREATED_SUBNETS:-no}

VPC_ID=$VPC_ID
VPC_CIDR=$VPC_CIDR
AZ=$AZ

PUBLIC_SUBNET_ID=$PUBLIC_SUBNET_ID
PRIVATE_SUBNET_IDS="$PRIVATE_SUBNET_ID"
EOF

  sno_create_route53_zones "$VPC_ID" "$AWS_REGION" "$BASE_DOMAIN" \
    || { sno_chmod_secrets; option_picked "Subnet registrate in sno.env: menu 7 → 6 per rimuoverle" >&2; return 1; }

  cat >> "$OUT" <<EOF || return 1

HOSTED_ZONE_ID=$HOSTED_ZONE_ID
PUBLIC_HOSTED_ZONE_ID=$PUBLIC_HOSTED_ZONE_ID
PRIVATE_HOSTED_ZONE_ID=$PRIVATE_HOSTED_ZONE_ID
SNO_OWNED_ZONE_IDS="$SNO_OWNED_ZONE_IDS"
EOF

  sno_chmod_secrets
  echo ""
  echo "✓ SNO will use existing VPC $VPC_ID (ROSA-safe: VPC/NAT not owned by SNO cleanup)"
  echo "  Public subnet:  $PUBLIC_SUBNET_ID"
  echo "  Private subnet: $PRIVATE_SUBNET_ID"
  echo "  Route53 base:   $BASE_DOMAIN"
  echo "  Next: SNO menu option 3 (deploy)"
  return 0
}

sno_setup_network() {
  echo ""
  echo "SNO network setup:"
  echo "  1) Create a new dedicated VPC (default SNO path)"
  echo "  2) Use an existing VPC — e.g. the same network as ROSA"
  read -r -p "Choose [1/2]: " _net </dev/tty || _net=1
  case "${_net:-1}" in
    2) sno_adopt_existing_vpc ;;
    *) sno_create_vpc ;;
  esac
}

sno_network_put() { printf '%s=%s\n' "$1" "$2" >> "$OUT"; }

sno_network_stop() {
  step_failed "$1"
  option_picked "Rete SNO incompleta: gli id gia' creati sono in sno.env. Per rimuoverli: menu 7 → 6 (cleanup)." >&2
}

sno_create_vpc() {
  umask 077
  cd "$SNO_DIR" || return 1
OUT="${SNO_DIR}/sno.env"

AWS_REGION="${AWS_REGION:-$(aws configure get region 2>/dev/null || echo us-east-2)}"
CLUSTER_NAME="${SNO_CLUSTER_NAME:-gm-sno-$(date +%y%m%d%H%M)}"
BASE_DOMAIN=sno.internal
VPC_CIDR=10.0.0.0/16
AZ="${AWS_REGION}a"

#====================================================
# Safety check: abort if sno.env already has a VPC
#====================================================
if [[ -f "${SNO_DIR}/sno.env" ]]; then
    existing_vpc=$(grep "^VPC_ID=" "$OUT" 2>/dev/null | tail -1 | cut -d'=' -f2 || true)
    if [[ -n "$existing_vpc" ]]; then
        echo ""
        echo "⚠️  WARNING: sno.env already exists with VPC_ID=$existing_vpc"
        echo ""
        echo "  Running this script will OVERWRITE sno.env and you will lose all"
        echo "  references to the existing VPC, subnets, NAT Gateway, and hosted zones."
        echo "  You will no longer be able to manage or delete those resources via this tool."
        echo ""
        printf "  Type 'yes' to create a NEW VPC anyway, or anything else to abort: "
        read -r confirm
        echo ""
        if [[ "$confirm" != "yes" ]]; then
            echo "  Aborted — sno.env unchanged."
            return 0
        fi
    fi
fi

# Every id is written to sno.env as soon as the resource exists, so that menu 7→6 can remove a partial network
cat > "$OUT" <<EOF || return 1
# Generated $(date)
AWS_REGION=$AWS_REGION
CLUSTER_NAME=$CLUSTER_NAME
BASE_DOMAIN=$BASE_DOMAIN
SNO_VPC_REUSED=no
SNO_CREATED_SUBNETS=no
VPC_CIDR=$VPC_CIDR
AZ=$AZ
EOF

#====================================================
# VPC
#====================================================
echo "==> Creating VPC"
VPC_ID=$(aws ec2 create-vpc \
  --cidr-block "$VPC_CIDR" \
  --query 'Vpc.VpcId' --output text --region "$AWS_REGION") && is_aws_id vpc "$VPC_ID" \
  || { sno_network_stop "ec2 create-vpc"; return 1; }
sno_network_put VPC_ID "$VPC_ID" || return 1

aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-support --region "$AWS_REGION" \
  || { sno_network_stop "ec2 modify-vpc-attribute (dns support)"; return 1; }
aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-hostnames --region "$AWS_REGION" \
  || { sno_network_stop "ec2 modify-vpc-attribute (dns hostnames)"; return 1; }

aws ec2 create-tags --resources "$VPC_ID" \
  --tags Key=Name,Value="${CLUSTER_NAME}-vpc" \
  --region "$AWS_REGION"

#====================================================
# Internet Gateway
#====================================================
echo "==> Creating Internet Gateway"
IGW_ID=$(aws ec2 create-internet-gateway \
  --query 'InternetGateway.InternetGatewayId' \
  --output text --region "$AWS_REGION") && is_aws_id igw "$IGW_ID" \
  || { sno_network_stop "ec2 create-internet-gateway"; return 1; }
sno_network_put IGW_ID "$IGW_ID" || return 1

aws ec2 attach-internet-gateway --vpc-id "$VPC_ID" --internet-gateway-id "$IGW_ID" --region "$AWS_REGION" \
  || { sno_network_stop "ec2 attach-internet-gateway"; return 1; }

aws ec2 create-tags --resources "$IGW_ID" \
  --tags Key=Name,Value="${CLUSTER_NAME}-igw" \
  --region "$AWS_REGION"

#====================================================
# Subnets
#====================================================
echo "==> Creating subnets"
PUBLIC_SUBNET_ID=$(aws ec2 create-subnet \
  --vpc-id "$VPC_ID" --cidr-block 10.0.10.0/24 \
  --availability-zone "$AZ" \
  --query 'Subnet.SubnetId' --output text --region "$AWS_REGION") && is_aws_id subnet "$PUBLIC_SUBNET_ID" \
  || { sno_network_stop "ec2 create-subnet (public)"; return 1; }
sno_network_put PUBLIC_SUBNET_ID "$PUBLIC_SUBNET_ID" || return 1

aws ec2 create-tags --resources "$PUBLIC_SUBNET_ID" \
  --tags Key=Name,Value="${CLUSTER_NAME}-public-subnet" \
  --region "$AWS_REGION"

PRIVATE_SUBNET_ID=$(aws ec2 create-subnet \
  --vpc-id "$VPC_ID" --cidr-block 10.0.1.0/24 \
  --availability-zone "$AZ" \
  --query 'Subnet.SubnetId' --output text --region "$AWS_REGION") && is_aws_id subnet "$PRIVATE_SUBNET_ID" \
  || { sno_network_stop "ec2 create-subnet (private)"; return 1; }
sno_network_put PRIVATE_SUBNET_IDS "\"$PRIVATE_SUBNET_ID\"" || return 1

aws ec2 create-tags --resources "$PRIVATE_SUBNET_ID" \
  --tags Key=Name,Value="${CLUSTER_NAME}-private-subnet" \
  --region "$AWS_REGION"

#====================================================
# Public Route Table
#====================================================
echo "==> Creating public route table"
PUB_RT=$(aws ec2 create-route-table \
  --vpc-id "$VPC_ID" \
  --query 'RouteTable.RouteTableId' \
  --output text --region "$AWS_REGION") && is_aws_id rtb "$PUB_RT" \
  || { sno_network_stop "ec2 create-route-table (public)"; return 1; }
sno_network_put PUB_RT "$PUB_RT" || return 1

aws ec2 create-tags --resources "$PUB_RT" \
  --tags Key=Name,Value="${CLUSTER_NAME}-public-rt" \
  --region "$AWS_REGION"

aws ec2 create-route --route-table-id "$PUB_RT" \
  --destination-cidr-block 0.0.0.0/0 \
  --gateway-id "$IGW_ID" --region "$AWS_REGION" \
  || { sno_network_stop "ec2 create-route (public)"; return 1; }

aws ec2 associate-route-table --route-table-id "$PUB_RT" \
  --subnet-id "$PUBLIC_SUBNET_ID" --region "$AWS_REGION" \
  || { sno_network_stop "ec2 associate-route-table (public)"; return 1; }

#====================================================
# NAT Gateway
#====================================================
echo "==> Creating NAT Gateway (this may take a few minutes)"
EIP_ALLOC_ID=$(aws ec2 allocate-address \
  --domain vpc \
  --query 'AllocationId' --output text --region "$AWS_REGION") && is_aws_id eipalloc "$EIP_ALLOC_ID" \
  || { sno_network_stop "ec2 allocate-address"; return 1; }
sno_network_put EIP_ALLOC_ID "$EIP_ALLOC_ID" || return 1

aws ec2 create-tags --resources "$EIP_ALLOC_ID" \
  --tags Key=Name,Value="${CLUSTER_NAME}-nat-eip" \
  --region "$AWS_REGION"

NAT_GW_ID=$(aws ec2 create-nat-gateway \
  --subnet-id "$PUBLIC_SUBNET_ID" \
  --allocation-id "$EIP_ALLOC_ID" \
  --query 'NatGateway.NatGatewayId' \
  --output text --region "$AWS_REGION") && is_aws_id nat "$NAT_GW_ID" \
  || { sno_network_stop "ec2 create-nat-gateway"; return 1; }
sno_network_put NAT_GW_ID "$NAT_GW_ID" || return 1

aws ec2 create-tags --resources "$NAT_GW_ID" \
  --tags Key=Name,Value="${CLUSTER_NAME}-nat" \
  --region "$AWS_REGION"

echo "==> Waiting for NAT Gateway to become available..."
aws ec2 wait nat-gateway-available \
  --nat-gateway-ids "$NAT_GW_ID" --region "$AWS_REGION" \
  || { sno_network_stop "ec2 wait nat-gateway-available"; return 1; }

#====================================================
# Private Route Table
#====================================================
echo "==> Creating private route table"
PRIV_RT=$(aws ec2 create-route-table \
  --vpc-id "$VPC_ID" \
  --query 'RouteTable.RouteTableId' \
  --output text --region "$AWS_REGION") && is_aws_id rtb "$PRIV_RT" \
  || { sno_network_stop "ec2 create-route-table (private)"; return 1; }
sno_network_put PRIV_RT "$PRIV_RT" || return 1

aws ec2 create-tags --resources "$PRIV_RT" \
  --tags Key=Name,Value="${CLUSTER_NAME}-private-rt" \
  --region "$AWS_REGION"

aws ec2 create-route --route-table-id "$PRIV_RT" \
  --destination-cidr-block 0.0.0.0/0 \
  --nat-gateway-id "$NAT_GW_ID" --region "$AWS_REGION" \
  || { sno_network_stop "ec2 create-route (private)"; return 1; }

aws ec2 associate-route-table --route-table-id "$PRIV_RT" \
  --subnet-id "$PRIVATE_SUBNET_ID" --region "$AWS_REGION" \
  || { sno_network_stop "ec2 associate-route-table (private)"; return 1; }

#====================================================
# Route53 Hosted Zones
# OpenShift requires BOTH public and private zones
#====================================================
sno_create_route53_zones "$VPC_ID" "$AWS_REGION" "$BASE_DOMAIN" \
  || { sno_network_stop "zone Route53"; return 1; }
sno_network_put HOSTED_ZONE_ID "$HOSTED_ZONE_ID" || return 1
sno_network_put PUBLIC_HOSTED_ZONE_ID "$PUBLIC_HOSTED_ZONE_ID" || return 1
sno_network_put PRIVATE_HOSTED_ZONE_ID "$PRIVATE_HOSTED_ZONE_ID" || return 1
sno_network_put SNO_OWNED_ZONE_IDS "\"$SNO_OWNED_ZONE_IDS\"" || return 1

sno_chmod_secrets
echo ""
echo "✓ Network infrastructure created successfully"
echo ""
echo "Summary:"
echo "  VPC ID: $VPC_ID"
echo "  Public Subnet: $PUBLIC_SUBNET_ID"
echo "  Private Subnet: $PRIVATE_SUBNET_ID"
echo "  NAT Gateway: $NAT_GW_ID"
echo "  Public Hosted Zone: $PUBLIC_HOSTED_ZONE_ID"
echo "  Private Hosted Zone: $PRIVATE_HOSTED_ZONE_ID"
echo ""
echo "Configuration saved to: $OUT"
echo "Next step: Run 02-create-bastion.sh"

}

sno_create_bastion_and_deploy() {
  umask 077
  cd "$SNO_DIR" || return 1
#====================================================
# Load environment variables
#====================================================
if [[ ! -f "${SNO_DIR}/sno.env" ]]; then
    echo "ERROR: sno.env not found!"
    echo "Please run 01-create-vpc.sh first"
    return 1
fi

sno_safe_source_sno_env
local _SNO_FIRST_CLUSTER_NAME="${CLUSTER_NAME}"

if [[ -n "${BASTION_INSTANCE_ID:-}" ]] && ! _sno_gone instance "$BASTION_INSTANCE_ID"; then
  echo "==> Ensuring bastion is running (Elastic IP)..."
  sno_ensure_bastion_ready || return 1
  sno_safe_source_sno_env
fi

#====================================================
# Configuration
#====================================================
#BASTION_INSTANCE_TYPE=t3.micro
BASTION_INSTANCE_TYPE=t3.large
BASTION_NAME="bastion-host-sno"
KEY_NAME="${BASTION_KEY_NAME:-${_SNO_FIRST_CLUSTER_NAME}-bastion}"

#====================================================
# Sanity checks
#====================================================
echo "==> Validating environment"

: "${AWS_REGION:?ERROR: AWS_REGION not set in sno.env}"
: "${CLUSTER_NAME:?ERROR: CLUSTER_NAME not set in sno.env}"
: "${VPC_ID:?ERROR: VPC_ID not set in sno.env}"
: "${PUBLIC_SUBNET_ID:?ERROR: PUBLIC_SUBNET_ID not set in sno.env}"

echo "  ✓ All required variables present"
echo ""
echo "Configuration:"
echo "  Cluster: $CLUSTER_NAME"
echo "  Region: $AWS_REGION"
echo "  VPC: $VPC_ID"
echo "  Instance Type: $BASTION_INSTANCE_TYPE"
echo "  Bastion Name: $BASTION_NAME"
echo ""

#====================================================
# SSH Key Pair
#====================================================
echo "==> Setting up SSH key pair for bastion"

KEY_FILE="${SNO_DIR}/${KEY_NAME}.pem"

if aws ec2 describe-key-pairs \
    --key-names "$KEY_NAME" \
    --region "$AWS_REGION" >/dev/null 2>&1; then
    echo "  ✓ Key pair already exists: $KEY_NAME"
    if [[ ! -f "$KEY_FILE" ]]; then
      option_picked "Bastion key $KEY_NAME exists in AWS but $KEY_FILE is missing on laptop"
      return 1
    fi
else
    echo "  → Creating key pair: $KEY_NAME"
    if ! aws ec2 create-key-pair \
        --key-name "$KEY_NAME" \
        --query 'KeyMaterial' \
        --output text \
        --region "$AWS_REGION" > "${KEY_FILE}.new" || [[ ! -s "${KEY_FILE}.new" ]]; then
      rm -f "${KEY_FILE}.new"
      step_failed "ec2 create-key-pair $KEY_NAME"; return 1
    fi
    mv -f "${KEY_FILE}.new" "$KEY_FILE" || return 1
    chmod 400 "$KEY_FILE"
    echo "  ✓ Key pair created and saved to: $KEY_FILE"
fi

# bastion ids are saved as soon as each resource exists, so that cleanup finds them after a failure
sno_env_set_key BASTION_KEY_NAME "$KEY_NAME" || return 1

local _bastion_reuse=no
if sno_bastion_instance_usable "${BASTION_INSTANCE_ID:-}"; then
  _bastion_reuse=yes
  echo ""
  echo "==> Reusing bastion ${BASTION_INSTANCE_ID} (skip SG create / new launch)"
  [[ -n "${BASTION_SG_ID:-}" ]] || BASTION_SG_ID=$(aws ec2 describe-instances --instance-ids "$BASTION_INSTANCE_ID" \
    --region "$AWS_REGION" --query 'Reservations[0].Instances[0].SecurityGroups[0].GroupId' --output text 2>/dev/null || true)
fi

if [[ "$_bastion_reuse" != yes ]]; then
#====================================================
# Security Group
#====================================================
echo ""
echo "==> Creating security group"

SG_NAME="${CLUSTER_NAME}-bastion-sg"
SG_DESCRIPTION="Security group for ${BASTION_NAME}"

# Check if security group already exists
EXISTING_SG=$(aws ec2 describe-security-groups \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=$SG_NAME" \
    --query 'SecurityGroups[0].GroupId' \
    --output text \
    --region "$AWS_REGION" 2>/dev/null) || { step_failed "ec2 describe-security-groups"; return 1; }

if [[ -n "$EXISTING_SG" && "$EXISTING_SG" != "None" ]]; then
    echo "  ✓ Security group already exists: $EXISTING_SG"
    BASTION_SG_ID="$EXISTING_SG"
else
    echo "  → Creating security group: $SG_NAME"
    BASTION_SG_ID=$(aws ec2 create-security-group \
        --group-name "$SG_NAME" \
        --description "$SG_DESCRIPTION" \
        --vpc-id "$VPC_ID" \
        --query 'GroupId' \
        --output text \
        --region "$AWS_REGION") && is_aws_id sg "$BASTION_SG_ID" \
        || { step_failed "ec2 create-security-group $SG_NAME"; return 1; }
    
    # Tag the security group
    aws ec2 create-tags \
        --resources "$BASTION_SG_ID" \
        --tags Key=Name,Value="$SG_NAME" \
               Key=Cluster,Value="$CLUSTER_NAME" \
        --region "$AWS_REGION"
    
    echo "  ✓ Security group created: $BASTION_SG_ID"
fi

sno_env_set_key BASTION_SG_ID "$BASTION_SG_ID" || return 1

#====================================================
# Security Group Rules
#====================================================
echo "==> Configuring security group rules"

# Check if SSH rule already exists
EXISTING_RULES=$(aws ec2 describe-security-groups \
    --group-ids "$BASTION_SG_ID" \
    --query 'SecurityGroups[0].IpPermissions[?FromPort==`22`]' \
    --output text \
    --region "$AWS_REGION" 2>/dev/null) || { step_failed "ec2 describe-security-groups $BASTION_SG_ID"; return 1; }

if [[ -z "$EXISTING_RULES" || "$EXISTING_RULES" == "None" ]]; then
    echo "  → Adding SSH ingress rule (0.0.0.0/0 on port 22)"
    aws ec2 authorize-security-group-ingress \
        --group-id "$BASTION_SG_ID" \
        --protocol tcp \
        --port 22 \
        --cidr 0.0.0.0/0 \
        --region "$AWS_REGION" || { step_failed "ec2 authorize-security-group-ingress"; return 1; }
    echo "  ✓ SSH rule added"
else
    echo "  ✓ SSH rule already exists"
fi

#====================================================
# Get Latest Amazon Linux 2023 AMI
#====================================================
echo ""
echo "==> Finding latest Amazon Linux 2023 AMI"

AMI_ID=$(aws ec2 describe-images \
    --owners amazon \
    --filters "Name=name,Values=al2023-ami-2023*-x86_64" \
              "Name=state,Values=available" \
    --query 'Images | sort_by(@, &CreationDate)[-1].ImageId' \
    --output text \
    --region "$AWS_REGION") || { step_failed "ec2 describe-images"; return 1; }

if [[ -z "$AMI_ID" || "$AMI_ID" == "None" ]]; then
    echo "ERROR: Could not find Amazon Linux 2023 AMI"
    return 1
fi

echo "  ✓ Using AMI: $AMI_ID"

#====================================================
# Check if bastion already exists
#====================================================
echo ""
echo "==> Checking for existing bastion instance"

EXISTING_INSTANCE=$(aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=$BASTION_NAME" \
              "Name=instance-state-name,Values=running,pending,stopping,stopped" \
    --query 'Reservations[0].Instances[0].InstanceId' \
    --output text \
    --region "$AWS_REGION" 2>/dev/null) || { step_failed "ec2 describe-instances (bastion)"; return 1; }

if [[ -n "$EXISTING_INSTANCE" && "$EXISTING_INSTANCE" != "None" ]]; then
    echo "  ✓ Bastion instance already exists: $EXISTING_INSTANCE"
    BASTION_INSTANCE_ID="$EXISTING_INSTANCE"
    
    # Get instance state
    INSTANCE_STATE=$(aws ec2 describe-instances \
        --instance-ids "$BASTION_INSTANCE_ID" \
        --query 'Reservations[0].Instances[0].State.Name' \
        --output text \
        --region "$AWS_REGION") || { step_failed "ec2 describe-instances $BASTION_INSTANCE_ID"; return 1; }
    
    echo "  → Current state: $INSTANCE_STATE"
    
    if [[ "$INSTANCE_STATE" == "stopped" ]]; then
        echo "  → Starting stopped instance..."
        aws ec2 start-instances \
            --instance-ids "$BASTION_INSTANCE_ID" \
            --region "$AWS_REGION" >/dev/null || { step_failed "ec2 start-instances"; return 1; }
    fi
else
    #====================================================
    # Launch Bastion Instance
    #====================================================
    echo "  → Launching new bastion instance"
    
    BASTION_INSTANCE_ID=$(aws ec2 run-instances \
        --image-id "$AMI_ID" \
        --instance-type "$BASTION_INSTANCE_TYPE" \
        --subnet-id "$PUBLIC_SUBNET_ID" \
        --security-group-ids "$BASTION_SG_ID" \
        --associate-public-ip-address \
        --key-name "$KEY_NAME" \
        --tag-specifications \
            "ResourceType=instance,Tags=[{Key=Name,Value=$BASTION_NAME},{Key=Cluster,Value=$CLUSTER_NAME}]" \
        --query 'Instances[0].InstanceId' \
        --output text \
        --region "$AWS_REGION") && is_aws_id i "$BASTION_INSTANCE_ID" \
        || { step_failed "ec2 run-instances (bastion)"; return 1; }
    
    echo "  ✓ Instance launched: $BASTION_INSTANCE_ID"
fi

fi

#====================================================
# Wait for instance to be running
#====================================================
echo ""
echo "==> Waiting for instance to be running..."

sno_env_set_key BASTION_INSTANCE_ID "$BASTION_INSTANCE_ID" || return 1

aws ec2 wait instance-running \
    --instance-ids "$BASTION_INSTANCE_ID" \
    --region "$AWS_REGION" || { step_failed "ec2 wait instance-running $BASTION_INSTANCE_ID"; return 1; }

echo "  ✓ Instance is running"

#====================================================
# Elastic IP (stable bastion SSH after stop/start)
#====================================================
echo ""
echo "==> Ensuring Elastic IP for bastion"
if [[ -n "${BASTION_EIP_ALLOC_ID:-}" ]] && aws ec2 describe-addresses \
    --allocation-ids "$BASTION_EIP_ALLOC_ID" --region "$AWS_REGION" &>/dev/null; then
  _eip_assoc=$(aws ec2 describe-addresses --allocation-ids "$BASTION_EIP_ALLOC_ID" --region "$AWS_REGION" \
    --query 'Addresses[0].AssociationId' --output text 2>/dev/null || true)
  if [[ -z "$_eip_assoc" || "$_eip_assoc" == "None" ]]; then
    aws ec2 associate-address --instance-id "$BASTION_INSTANCE_ID" \
      --allocation-id "$BASTION_EIP_ALLOC_ID" --region "$AWS_REGION" >/dev/null \
      || { step_failed "ec2 associate-address"; return 1; }
    echo "  ✓ Re-associated existing Elastic IP"
  else
    echo "  ✓ Elastic IP already associated"
  fi
else
  BASTION_EIP_ALLOC_ID=$(aws ec2 allocate-address --domain vpc --region "$AWS_REGION" \
    --query AllocationId --output text) && is_aws_id eipalloc "$BASTION_EIP_ALLOC_ID" \
    || { step_failed "ec2 allocate-address (bastion)"; return 1; }
  sno_env_set_key BASTION_EIP_ALLOC_ID "$BASTION_EIP_ALLOC_ID" || return 1
  aws ec2 associate-address --instance-id "$BASTION_INSTANCE_ID" \
    --allocation-id "$BASTION_EIP_ALLOC_ID" --region "$AWS_REGION" >/dev/null \
    || { step_failed "ec2 associate-address"; return 1; }
  aws ec2 create-tags --resources "$BASTION_EIP_ALLOC_ID" \
    --tags Key=Name,Value="${CLUSTER_NAME}-bastion-eip" Key=Cluster,Value="$CLUSTER_NAME" \
    --region "$AWS_REGION"
  echo "  ✓ Allocated new Elastic IP: $BASTION_EIP_ALLOC_ID"
fi
BASTION_PUBLIC_IP=$(aws ec2 describe-addresses --allocation-ids "$BASTION_EIP_ALLOC_ID" \
  --region "$AWS_REGION" --query 'Addresses[0].PublicIp' --output text) || BASTION_PUBLIC_IP=""
[[ -n "$BASTION_PUBLIC_IP" && "$BASTION_PUBLIC_IP" != "None" ]] || { step_failed "IP pubblico del bastion"; return 1; }

#====================================================
# Get Instance Details
#====================================================
echo ""
echo "==> Retrieving instance details"

BASTION_PRIVATE_IP=$(aws ec2 describe-instances \
    --instance-ids "$BASTION_INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].PrivateIpAddress' \
    --output text \
    --region "$AWS_REGION" || true)

echo "  Public IP: $BASTION_PUBLIC_IP"
echo "  Private IP: $BASTION_PRIVATE_IP"

#====================================================
# Update sno.env
#====================================================
echo ""
echo "==> Updating sno.env"

local _k _v
for _k in BASTION_NAME BASTION_SG_ID BASTION_INSTANCE_ID BASTION_PUBLIC_IP BASTION_PRIVATE_IP BASTION_KEY_NAME BASTION_EIP_ALLOC_ID; do
  if [[ "$_k" == BASTION_KEY_NAME ]]; then _v="$KEY_NAME"; else _v="${!_k:-}"; fi
  sno_env_set_key "$_k" "$_v" || return 1
done

echo "  ✓ Configuration saved to sno.env"

#====================================================
# Summary
#====================================================
echo ""
echo "=============================================="
echo "✓ Bastion host ready"
echo "=============================================="
echo ""
echo "  Name:        $BASTION_NAME"
echo "  Instance ID: $BASTION_INSTANCE_ID"
echo "  Public IP:   $BASTION_PUBLIC_IP"
echo "  Key:         $KEY_FILE"
echo ""
echo "Starting automated deployment pipeline..."
echo ""

local _total="${SNO_DEPLOY_COUNT:-1}" _i _cname _ok_n
stats_sno_install_attempt menu "${_total}"
sno_scrub_invalid_env_assignments
sno_env_set_key SNO_DEPLOY_COUNT "${_total}"
sno_ensure_subnet_templates_in_env
if [[ "${SNO_DEPLOY_PARALLEL:-no}" == yes && "$_total" -gt 1 ]]; then
  sno_ensure_bastion_parallel_headroom || return 1
fi

if [[ "${SNO_DEPLOY_PARALLEL:-no}" == "yes" && "$_total" -gt 1 ]]; then
  echo "=============================================="
  echo "  Deploying ${_total} SNO in PARALLEL (max ${SNO_DEPLOY_PARALLEL_MAX}) on bastion"
  echo "  ETA ~45 min for full batch (vs ~$((_total * 45))+ min sequential)"
  echo "  Per-cluster logs: ${SNO_DIR}/<cluster>.install.log"
  echo "=============================================="
  sno_log_step "parallel batch start (max ${SNO_DEPLOY_PARALLEL_MAX} openshift-install on bastion)"
else
  echo "=============================================="
  echo "  Deploying ${_total} SNO cluster(s) on bastion (sequential)"
  echo "  ~40-50 minutes each (~$((_total * 45))+ min total)"
  echo "=============================================="
fi
echo ""

_ok_n=0
if [[ "${SNO_DEPLOY_PARALLEL:-no}" == "yes" && "$_total" -gt 1 ]]; then
  local -a _cnames=()
  sno_prepare_all_cluster_env_files "$_total" _cnames || return 1
  if sno_run_parallel_installs_on_bastion _cnames; then
    _ok_n="${#_cnames[@]}"
  else
    local _cn
    for _cn in "${_cnames[@]}"; do
      # successo = marcato SNO_READY (oc get nodes OK), non la sola presenza del kubeconfig
      if sno_cluster_ready_flag "$_cn"; then _ok_n=$((_ok_n + 1)); fi
    done
  fi
else
  for _i in $(seq 1 "$_total"); do
    _cname=$(sno_prepare_cluster_slot "$_i" "$_total") || return 1
    echo ""
    sno_log_step "SNO cluster ${_i}/${_total}: ${_cname} deploy start (~40-50 min IPI)"
    if sno_deploy_one_cluster_via_bastion "$_cname" && sno_mark_cluster_ready "$_cname"; then
      _ok_n=$((_ok_n + 1))
    else
      option_picked "SNO install failed for ${_cname} — vedi log sul bastion; per riprovare solo questo slot: menu 7→8 (clear failed) poi ./rosa_hcp.sh sno-deploy-one ${_cname}. NON rilanciare l'intero batch."
      break
    fi
  done
fi

echo ""
if [[ "$_ok_n" -eq "$_total" ]]; then
  option_picked_green "SNO deploy complete: ${_ok_n}/${_total} cluster(s)."
  stats_complete_sno_install_batch ok "${_total}" "${_ok_n}" "openshift=${CLUSTER_OPENSHIFT_VERSION:-default}"
else
  option_picked "SNO deploy partial: ${_ok_n}/${_total} cluster(s) ready."
  stats_complete_sno_install_batch partial "${_total}" "${_ok_n}"
  [[ "$_ok_n" -gt 0 ]] || return 1
fi

}

# P11: 0 se la risorsa AWS non esiste più (NotFound / terminated / deleted); 1 se presente o non verificabile
_sno_gone() {
  local kind="$1" id="$2" out="" rc=0 r="${AWS_REGION:-}"
  [[ -n "$id" ]] || return 0
  case "$kind" in
    vpc)      out=$(aws ec2 describe-vpcs --vpc-ids "$id" --region "$r" --query 'Vpcs[0].VpcId' --output text 2>&1) || rc=$? ;;
    subnet)   out=$(aws ec2 describe-subnets --subnet-ids "$id" --region "$r" --query 'Subnets[0].SubnetId' --output text 2>&1) || rc=$? ;;
    nat)      out=$(aws ec2 describe-nat-gateways --nat-gateway-ids "$id" --region "$r" --query 'NatGateways[0].State' --output text 2>&1) || rc=$?
              if [[ $rc -eq 0 && ( "$out" == deleted || "$out" == None ) ]]; then return 0; fi ;;
    instance) out=$(aws ec2 describe-instances --instance-ids "$id" --region "$r" --query 'Reservations[0].Instances[0].State.Name' --output text 2>&1) || rc=$?
              if [[ $rc -eq 0 && "$out" == terminated ]]; then return 0; fi ;;
    sg)       out=$(aws ec2 describe-security-groups --group-ids "$id" --region "$r" --query 'SecurityGroups[0].GroupId' --output text 2>&1) || rc=$? ;;
    eip)      out=$(aws ec2 describe-addresses --allocation-ids "$id" --region "$r" --query 'Addresses[0].AllocationId' --output text 2>&1) || rc=$? ;;
    rt)       out=$(aws ec2 describe-route-tables --route-table-ids "$id" --region "$r" --query 'RouteTables[0].RouteTableId' --output text 2>&1) || rc=$? ;;
    igw)      out=$(aws ec2 describe-internet-gateways --internet-gateway-ids "$id" --region "$r" --query 'InternetGateways[0].InternetGatewayId' --output text 2>&1) || rc=$? ;;
    key)      out=$(aws ec2 describe-key-pairs --key-names "$id" --region "$r" --query 'KeyPairs[0].KeyName' --output text 2>&1) || rc=$? ;;
    zone)     out=$(aws route53 get-hosted-zone --id "$id" --query 'HostedZone.Id' --output text 2>&1) || rc=$? ;;
    *) return 1 ;;
  esac
  if [[ $rc -ne 0 && ( "$out" == *NotFound* || "$out" == *NoSuchHostedZone* ) ]]; then return 0; fi
  return 1
}

# Svuota una hosted zone (tutto tranne NS/SOA) così delete-hosted-zone non fallisce con HostedZoneNotEmpty
_sno_purge_zone() {
  local z="$1" recs rec
  [[ -n "$z" ]] || return 0
  recs=$(aws route53 list-resource-record-sets --hosted-zone-id "$z" \
      --query "ResourceRecordSets[?Type != 'NS' && Type != 'SOA']" --output json 2>/dev/null || echo "[]")
  echo "$recs" | jq -c '.[]?' 2>/dev/null | while read -r rec; do
    aws route53 change-resource-record-sets --hosted-zone-id "$z" \
        --change-batch "{\"Changes\":[{\"Action\":\"DELETE\",\"ResourceRecordSet\":$rec}]}" \
        2>/dev/null || true
  done || true
  return 0
}

# Prints: owned (created by this script) | foreign (user's zone: never delete it) | gone | unknown
sno_zone_ownership() {
  local z="$1" info name priv comment
  [[ "$z" != "${SNO_PUBLIC_INGRESS_ZONE_ID:-}" ]] || { echo foreign; return 0; }
  if ! info=$(aws route53 get-hosted-zone --id "$z" \
      --query 'HostedZone.[Name,Config.PrivateZone,Config.Comment]' --output text 2>&1); then
    if [[ "$info" == *NoSuchHostedZone* ]]; then echo gone; else echo unknown; fi
    return 0
  fi
  IFS=$'\t' read -r name priv comment <<< "$info"
  # comment and sno.internal rules cover sno.env files written before SNO_OWNED_ZONE_IDS existed
  if [[ " ${SNO_OWNED_ZONE_IDS:-} " == *" $z "* \
      || "$comment" == "Public zone for OpenShift SNO" || "$comment" == "Private zone for OpenShift SNO" \
      || ( "$priv" == [Tt]rue && "$name" == "sno.internal." ) ]]; then
    echo owned
  else
    echo foreign
  fi
}

# Zone not owned by the script: removes only the records under <cluster>.<zone>. $1=zone id, then cluster names
_sno_purge_zone_cluster_records() {
  local z="$1" zname recs rec c
  shift
  zname=$(aws route53 get-hosted-zone --id "$z" --query 'HostedZone.Name' --output text 2>/dev/null) || return 1
  [[ -n "$zname" && "$zname" != "None" ]] || return 1
  recs=$(aws route53 list-resource-record-sets --hosted-zone-id "$z" \
      --query "ResourceRecordSets[?Type != 'NS' && Type != 'SOA']" --output json 2>/dev/null) || return 1
  for c in "$@"; do
    [[ -n "$c" ]] || continue
    printf '%s' "$recs" | jq -c --arg s "${c}.${zname}" '.[]? | select(.Name == $s or (.Name | endswith("." + $s)))' 2>/dev/null \
      | while read -r rec; do
          aws route53 change-resource-record-sets --hosted-zone-id "$z" \
              --change-batch "{\"Changes\":[{\"Action\":\"DELETE\",\"ResourceRecordSet\":$rec}]}" >/dev/null 2>&1 || true
        done || true
  done
  return 0
}

sno_cleanup_all() {
  cd "$SNO_DIR" || return 1
#====================================================
# Cleanup - deletes all SNO resources (uso: sno_cleanup_all [--yes])
# Ogni ✓ è confermato da describe; se qualcosa resta, sno.env/.pem/key pair NON vengono cancellati.
#====================================================
local _yes=no _c _f _sn _try _line _assoc _rt
[[ "${1:-}" == --yes ]] && _yes=yes

if [[ ! -f "${SNO_DIR}/sno.env" ]]; then
    echo "sno.env not found - nothing to clean up"
    return 0
fi

# zone variables must come from this sno.env only, not from a file sourced earlier in the session
unset SNO_OWNED_ZONE_IDS SNO_PRIVATE_PUBLIC_ZONE_ID SNO_PRIVATE_HOSTED_ZONE_ID SNO_PUBLIC_INGRESS_ZONE_ID \
  PUBLIC_HOSTED_ZONE_ID PRIVATE_HOSTED_ZONE_ID
sno_safe_source_sno_env

echo "=============================================="
echo "WARNING: This will delete all resources"
echo "=============================================="
echo "Cluster slot: $CLUSTER_NAME"
[[ -n "${SNO_READY_CLUSTERS:-}" ]] && echo "Ready list: $SNO_READY_CLUSTERS"
echo "Region: $AWS_REGION"
echo "VPC: ${VPC_ID:-none}"
echo ""
if [[ "${DELETE_EVERYTHING:-}" != "yes" && "$_yes" != yes ]]; then
  echo "Press Ctrl+C to cancel, or Enter to continue..."
  read -r _ </dev/tty || { echo "Nessun TTY e nessun --yes: nulla cancellato." >&2; return 1; }
fi

#====================================================
# Snapshot PRIMA del destroy (destroy rimuove sno.env.<cluster>): cluster noti e subnet SNO
#====================================================
local -a _names=() _subnets=()
local -A _seen_n=() _seen_s=()
while read -r _c; do
  [[ -n "$_c" && "$_c" =~ ^[A-Za-z0-9] && -z "${_seen_n[$_c]:-}" ]] || continue
  _seen_n[$_c]=1
  _names+=("$_c")
done < <(sno_cluster_names_for_display 2>/dev/null || true)
for _f in "${SNO_DIR}/sno.env" "${SNO_DIR}"/sno.env.*; do
  [[ -f "$_f" && "$_f" != *.bak ]] || continue
  # VPC dedicata: tutte le subnet vanno via col VPC; VPC condivisa: solo quelle create da SNO
  _line=$( ( sno_safe_source_sno_env "$_f" >/dev/null 2>&1 || exit 0
             if [[ "${SNO_VPC_REUSED:-}" != yes || "${SNO_CREATED_SUBNETS:-}" == yes ]]; then
               echo "${PUBLIC_SUBNET_ID:-} ${PRIVATE_SUBNET_IDS:-}"
             fi ) 2>/dev/null || true )
  for _sn in $_line; do
    [[ "$_sn" == subnet-* && -z "${_seen_s[$_sn]:-}" ]] || continue
    _seen_s[$_sn]=1
    _subnets+=("$_sn")
  done
done
echo "Cluster noti: ${_names[*]:-nessuno}"
echo "Subnet SNO da rimuovere: ${_subnets[*]:-nessuna}"

#====================================================
# Delete OpenShift cluster(s) — se uno fallisce NON si tocca bastion/rete (il bastion ha i metadata)
# (sno_destroy_cluster_install_dir rimuove anche cartella locale e sno.env.<cluster> a destroy riuscito)
#====================================================
echo ""
echo "==> Destroying OpenShift cluster(s)"
local _failed_c=0
if [[ ${#_names[@]} -gt 0 ]]; then
  for _c in "${_names[@]}"; do
    if ! sno_destroy_cluster_install_dir "$_c"; then
      _failed_c=$((_failed_c + 1))
      echo "  ✗ destroy FALLITO: $_c" >&2
    fi
  done
fi
if [[ $_failed_c -gt 0 ]]; then
  echo "ERRORE: ${_failed_c} cluster non distrutti — cleanup interrotto, bastion/rete/sno.env intatti." >&2
  return 1
fi
echo "  ✓ Cluster destroy completato"
sno_safe_source_sno_env

local _blocking=0

#====================================================
# Delete Bastion (if exists)
#====================================================
if [[ -n "${BASTION_INSTANCE_ID:-}" ]]; then
    echo ""
    echo "==> Terminating bastion instance"
    aws ec2 terminate-instances --instance-ids "$BASTION_INSTANCE_ID" --region "$AWS_REGION" >/dev/null || true
    echo "  → Waiting for instance to terminate..."
    aws ec2 wait instance-terminated --instance-ids "$BASTION_INSTANCE_ID" --region "$AWS_REGION" 2>/dev/null || true
    if _sno_gone instance "$BASTION_INSTANCE_ID"; then echo "  ✓ Bastion terminated"
    else echo "  ✗ Bastion ancora presente: $BASTION_INSTANCE_ID" >&2; _blocking=$((_blocking + 1)); fi
fi

if [[ -n "${BASTION_EIP_ALLOC_ID:-}" ]]; then
    echo "==> Releasing bastion Elastic IP"
    aws ec2 release-address --allocation-id "$BASTION_EIP_ALLOC_ID" --region "$AWS_REGION" 2>/dev/null || true
    if _sno_gone eip "$BASTION_EIP_ALLOC_ID"; then echo "  ✓ Bastion EIP released"
    else echo "  ✗ Bastion EIP ancora presente: $BASTION_EIP_ALLOC_ID" >&2; _blocking=$((_blocking + 1)); fi
fi

if [[ -n "${BASTION_SG_ID:-}" ]]; then
    echo "==> Deleting bastion security group"
    for _try in 1 2 3 4 5 6; do
      aws ec2 delete-security-group --group-id "$BASTION_SG_ID" --region "$AWS_REGION" 2>/dev/null || true
      _sno_gone sg "$BASTION_SG_ID" && break
      sleep 10
    done
    if _sno_gone sg "$BASTION_SG_ID"; then echo "  ✓ Security group deleted"
    else echo "  ✗ Security group ancora presente: $BASTION_SG_ID" >&2; _blocking=$((_blocking + 1)); fi
fi

#====================================================
# Delete Route53 hosted zones (svuotate prima: pubblica E privata)
#====================================================
# Si cancellano solo le zone create dallo script; una zona delegata dall'utente resta (si tolgono i record dei cluster)
echo ""
echo "==> Deleting Route53 hosted zones"
local -A _seen_z=()
for _c in "${PUBLIC_HOSTED_ZONE_ID:-}" "${PRIVATE_HOSTED_ZONE_ID:-}" \
    "${SNO_PRIVATE_PUBLIC_ZONE_ID:-}" "${SNO_PRIVATE_HOSTED_ZONE_ID:-}" ${SNO_OWNED_ZONE_IDS:-}; do
    [[ -n "$_c" ]] || continue
    [[ -z "${_seen_z[$_c]:-}" ]] || continue
    _seen_z[$_c]=1
    case "$(sno_zone_ownership "$_c")" in
      gone) echo "  ✓ Zone già assente: $_c" ;;
      foreign)
        echo "  → Zona $_c CONSERVATA (non creata dallo script): rimuovo solo i record dei cluster SNO"
        _sno_purge_zone_cluster_records "$_c" ${_names[@]+"${_names[@]}"} \
          || echo "  ⚠ record della zona $_c non verificati: controllali in Route 53" >&2 ;;
      owned)
        echo "  → Emptying zone $_c (record non NS/SOA)"
        _sno_purge_zone "$_c" || true
        aws route53 delete-hosted-zone --id "$_c" >/dev/null 2>&1 || true
        if _sno_gone zone "$_c"; then echo "  ✓ Zone deleted: $_c"
        else echo "  ✗ Zone ancora presente: $_c" >&2; _blocking=$((_blocking + 1)); fi ;;
      *) echo "  ✗ Zona $_c non verificabile" >&2; _blocking=$((_blocking + 1)) ;;
    esac
done

#====================================================
# Delete NAT Gateway and EIP (skip when VPC is shared with ROSA)
#====================================================
if [[ "${SNO_VPC_REUSED:-}" == "yes" ]]; then
    echo ""
    echo "==> Keeping VPC, IGW, NAT and route tables (SNO_VPC_REUSED=yes — shared with ROSA/other)"
else
  if [[ -n "${NAT_GW_ID:-}" ]]; then
    echo ""
    echo "==> Deleting NAT Gateway"
    aws ec2 delete-nat-gateway --nat-gateway-id "$NAT_GW_ID" --region "$AWS_REGION" >/dev/null 2>&1 || true
    echo "  → Waiting for NAT Gateway deletion (this may take a few minutes)..."
    aws ec2 wait nat-gateway-deleted --nat-gateway-ids "$NAT_GW_ID" --region "$AWS_REGION" 2>/dev/null || true
    if _sno_gone nat "$NAT_GW_ID"; then echo "  ✓ NAT Gateway deleted"
    else echo "  ✗ NAT Gateway ancora presente: $NAT_GW_ID" >&2; _blocking=$((_blocking + 1)); fi
  fi
  if [[ -n "${EIP_ALLOC_ID:-}" ]]; then
    echo "==> Releasing Elastic IP"
    aws ec2 release-address --allocation-id "$EIP_ALLOC_ID" --region "$AWS_REGION" 2>/dev/null || true
    if _sno_gone eip "$EIP_ALLOC_ID"; then echo "  ✓ EIP released"
    else echo "  ✗ EIP ancora presente: $EIP_ALLOC_ID" >&2; _blocking=$((_blocking + 1)); fi
  fi
  for _rt in "${PUB_RT:-}" "${PRIV_RT:-}"; do
    [[ -n "$_rt" ]] || continue
    echo "==> Deleting route table $_rt"
    for _assoc in $(aws ec2 describe-route-tables --route-table-ids "$_rt" \
        --query 'RouteTables[0].Associations[?!Main].RouteTableAssociationId' \
        --output text --region "$AWS_REGION" 2>/dev/null || true); do
      aws ec2 disassociate-route-table --association-id "$_assoc" --region "$AWS_REGION" 2>/dev/null || true
    done
    aws ec2 delete-route-table --route-table-id "$_rt" --region "$AWS_REGION" 2>/dev/null || true
    if _sno_gone rt "$_rt"; then echo "  ✓ Route table deleted: $_rt"
    else echo "  ✗ Route table ancora presente: $_rt" >&2; _blocking=$((_blocking + 1)); fi
  done
  if [[ -n "${IGW_ID:-}" && -n "${VPC_ID:-}" ]]; then
    echo ""
    echo "==> Deleting Internet Gateway"
    aws ec2 detach-internet-gateway --internet-gateway-id "$IGW_ID" --vpc-id "$VPC_ID" --region "$AWS_REGION" 2>/dev/null || true
    aws ec2 delete-internet-gateway --internet-gateway-id "$IGW_ID" --region "$AWS_REGION" 2>/dev/null || true
    if _sno_gone igw "$IGW_ID"; then echo "  ✓ Internet Gateway deleted"
    else echo "  ✗ Internet Gateway ancora presente: $IGW_ID" >&2; _blocking=$((_blocking + 1)); fi
  fi
fi

#====================================================
# Delete subnets (main + sno.env.<cluster>, snapshot iniziale) e VPC dedicata
#====================================================
if [[ ${#_subnets[@]} -gt 0 ]]; then
  echo ""
  echo "==> Deleting subnets (${#_subnets[@]})"
  for _sn in "${_subnets[@]}"; do
    for _try in 1 2 3 4 5 6; do
      aws ec2 delete-subnet --subnet-id "$_sn" --region "$AWS_REGION" 2>/dev/null || true
      _sno_gone subnet "$_sn" && break
      sleep 10
    done
    if _sno_gone subnet "$_sn"; then echo "  ✓ Subnet deleted: $_sn"
    else echo "  ✗ Subnet ancora presente: $_sn" >&2; _blocking=$((_blocking + 1)); fi
  done
fi

if [[ "${SNO_VPC_REUSED:-}" != "yes" && -n "${VPC_ID:-}" ]]; then
    echo ""
    echo "==> Deleting VPC"
    aws ec2 delete-vpc --vpc-id "$VPC_ID" --region "$AWS_REGION" 2>/dev/null || true
    if _sno_gone vpc "$VPC_ID"; then echo "  ✓ VPC deleted"
    else echo "  ✗ VPC ancora presente: $VPC_ID" >&2; _blocking=$((_blocking + 1)); fi
fi

#====================================================
# Se qualcosa resta: NON cancellare sno.env, .pem, key pair
#====================================================
if [[ $_blocking -gt 0 ]]; then
  echo ""
  echo "=============================================="
  echo "✗ Cleanup INCOMPLETO: ${_blocking} risorse ancora presenti (vedi ✗ sopra)." >&2
  echo "  sno.env, ${SNO_DIR}/$(sno_bastion_key_name).pem e key pair AWS conservati: risolvi e rilancia il cleanup." >&2
  echo "=============================================="
  return 1
fi

#====================================================
# Delete SSH Key Pair (solo a cleanup completo)
#====================================================
KEY_NAME="$(sno_bastion_key_name)"
if aws ec2 describe-key-pairs --key-names "$KEY_NAME" --region "$AWS_REGION" >/dev/null 2>&1; then
    echo ""
    echo "==> Deleting bastion SSH key pair"
    aws ec2 delete-key-pair --key-name "$KEY_NAME" --region "$AWS_REGION" 2>/dev/null || true
    if _sno_gone key "$KEY_NAME"; then echo "  ✓ Bastion key pair deleted from AWS"
    else echo "  ✗ Key pair ancora presente: $KEY_NAME (.pem e sno.env conservati)" >&2; return 1; fi
fi

#====================================================
# Clean up local files (cartelle cluster e sno.env.<cluster> già rimosse dal destroy)
#====================================================
echo ""
echo "==> Cleaning up local files"
if [[ ${#_names[@]} -gt 0 ]]; then
  for _c in "${_names[@]}"; do
    rm -f "${SNO_DIR}/sno.env.${_c}" "${SNO_DIR}/${_c}.install.log"
  done
fi
rm -f "${SNO_DIR}/${KEY_NAME}.pem" "${SNO_DIR}/sno.env._batch_base"
rm -f "${SNO_DIR}/sno.env"

echo "  ✓ Local files cleaned up"

echo ""
echo "=============================================="
echo "✓ Cleanup complete"
echo "=============================================="

}

sno_clear_failed() {
#====================================================
# Clean failed SNO installation and retry
# Uso: sno_clear_failed [<cluster>] [--yes]
#====================================================
local _arg _yes=no _tty=no _target="" _vn _ready_flag _typed
for _arg in "$@"; do
  case "$_arg" in
    --yes|-y) _yes=yes ;;
    -*) echo "Usage: rosa_hcp.sh sno-clear-failed [<cluster>] [--yes]" >&2; return 2 ;;
    *) _target="$_arg" ;;
  esac
done
{ : </dev/tty; } 2>/dev/null && _tty=yes
if [[ "$_yes" != yes && "$_tty" != yes ]]; then
  echo "sno-clear-failed: nessun TTY e nessun --yes — non faccio nulla." >&2
  return 1
fi
cd "$SNO_DIR" || return 1

if [[ ! -f "${SNO_DIR}/sno.env" ]]; then
    echo "ERROR: sno.env not found!"
    return 1
fi

sno_safe_source_sno_env
if [[ -z "${VPC_ID:-}" ]]; then
  echo "ERROR: VPC_ID mancante in sno.env — rifiuto di cercare/terminare risorse senza filtro VPC" >&2
  return 1
fi
if [[ -z "$_target" ]]; then
  if [[ "$_tty" != yes ]]; then
    echo "ERROR: senza TTY indica il cluster: sno-clear-failed <cluster> --yes" >&2
    return 1
  fi
  if ! _target=$(sno_prompt_pick_cluster "pulizia install fallito / retry"); then
    return 1
  fi
fi
if [[ ! "$_target" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  echo "ERROR: nome cluster non valido: '${_target}'" >&2
  return 1
fi
_vn=$(_sno_env_varname "$_target")
_ready_flag=$(grep "^SNO_READY_${_vn}=" "${SNO_DIR}/sno.env" 2>/dev/null | tail -1 | cut -d= -f2- || true)
if [[ "$_ready_flag" == yes ]]; then
  option_picked "RIFIUTATO: ${_target} è marcato SNO_READY_${_vn}=yes (master Up?)."
  option_picked "Per forzare: SNO_FORCE_CLEAR=yes ./rosa_hcp.sh sno-clear-failed ${_target}"
  [[ "${SNO_FORCE_CLEAR:-}" == yes ]] || return 1
fi
if [[ "$_yes" != yes ]]; then
  echo "ATTENZIONE: verranno distrutte/pulite le risorse AWS di ${_target} (VPC ${VPC_ID})."
  read -r -p "Digita il nome esatto del cluster per confermare: " _typed </dev/tty || _typed=
  if [[ "$_typed" != "$_target" ]]; then
    option_picked "Annullato (nome non corrispondente) — nulla modificato"
    return 1
  fi
fi
CLUSTER_NAME="$_target"
sno_env_set_key CLUSTER_NAME "$_target"

echo "╔═══════════════════════════════════════════════════════╗"
echo "║       Clean Failed Installation and Retry             ║"
echo "╚═══════════════════════════════════════════════════════╝"
echo "  Target cluster: $_target"
echo ""

#====================================================
# 1. Destroy via openshift-install (metadata sul bastion) — nessuna terminate grezza se riesce
#====================================================
INSTALL_DIR="${SNO_DIR}/${_target}"
echo "==> Destroying failed installation (openshift-install destroy)"
if ! sno_destroy_cluster_install_dir "$_target" keep-state; then
  echo "ERRORE: destroy fallito — nessuna terminate grezza, nulla rimosso. Risolvi e riprova." >&2
  return 1
fi
if [[ "${SNO_LAST_DESTROY_RAN:-no}" == yes ]]; then
  echo "  ✓ Cluster resources destroyed by openshift-install (salto pulizia grezza EC2/LB/SG/DNS)"
else
  echo "  → Nessun metadata.json (bastion/laptop): pulizia grezza limitata a VPC ${VPC_ID} e nome esatto"
  _infra_re="^${_target}-[a-z0-9]{5}(-|\$)"

  #==================================================
  # 2. EC2 orfane (solo nel VPC, nome <cluster>-<5 char>-master|bootstrap)
  #==================================================
  echo ""
  echo "==> Cleaning up EC2 instances"
  BOOTSTRAP_IDS=$(aws ec2 describe-instances \
      --filters "Name=vpc-id,Values=${VPC_ID}" \
                "Name=tag:Name,Values=${_target}-?????-bootstrap*" \
                "Name=instance-state-name,Values=running,pending,stopping,stopped" \
      --query 'Reservations[].Instances[].InstanceId' --output text \
      --region "$AWS_REGION" 2>/dev/null || echo "")
  MASTER_IDS=$(aws ec2 describe-instances \
      --filters "Name=vpc-id,Values=${VPC_ID}" \
                "Name=tag:Name,Values=${_target}-?????-master-*" \
                "Name=instance-state-name,Values=running,pending,stopping,stopped" \
      --query 'Reservations[].Instances[].InstanceId' --output text \
      --region "$AWS_REGION" 2>/dev/null || echo "")
  if [[ -n "$BOOTSTRAP_IDS$MASTER_IDS" ]]; then
    echo "  → Terminating (VPC ${VPC_ID}): $BOOTSTRAP_IDS $MASTER_IDS"
    aws ec2 terminate-instances --instance-ids $BOOTSTRAP_IDS $MASTER_IDS \
        --region "$AWS_REGION" >/dev/null || true
    echo "  → Waiting for instances to terminate..."
    sleep 15
  else
    echo "  ✓ No bootstrap/master instances to clean"
  fi

  #==================================================
  # 3. Load Balancers (VPC + nome infraID esatto)
  #==================================================
  echo ""
  echo "==> Cleaning up Load Balancers"
  local lb lb_arn tg_arn
  for lb in $(aws elb describe-load-balancers \
      --query "LoadBalancerDescriptions[?VPCId=='${VPC_ID}'].LoadBalancerName" \
      --output text --region "$AWS_REGION" 2>/dev/null || echo ""); do
    [[ "$lb" =~ $_infra_re ]] || continue
    echo "  → Deleting Classic LB: $lb"
    aws elb delete-load-balancer --load-balancer-name "$lb" --region "$AWS_REGION" 2>/dev/null || true
  done
  while read -r lb lb_arn; do
    [[ -n "$lb_arn" && "$lb" =~ $_infra_re ]] || continue
    echo "  → Deleting v2 LB: $lb"
    aws elbv2 delete-load-balancer --load-balancer-arn "$lb_arn" --region "$AWS_REGION" 2>/dev/null || true
    sleep 5
    for tg_arn in $(aws elbv2 describe-target-groups --load-balancer-arn "$lb_arn" \
        --query 'TargetGroups[].TargetGroupArn' --output text --region "$AWS_REGION" 2>/dev/null || echo ""); do
      aws elbv2 delete-target-group --target-group-arn "$tg_arn" --region "$AWS_REGION" 2>/dev/null || true
    done
  done < <(aws elbv2 describe-load-balancers \
      --query "LoadBalancers[?VpcId=='${VPC_ID}'].[LoadBalancerName,LoadBalancerArn]" \
      --output text --region "$AWS_REGION" 2>/dev/null || true)

  #==================================================
  # 4. Security Groups dell'installer (tag kubernetes.io/cluster/<infraID>, solo nel VPC)
  #==================================================
  echo ""
  echo "==> Cleaning up Security Groups"
  INSTALLER_SGS=$(aws ec2 describe-security-groups \
      --filters "Name=vpc-id,Values=${VPC_ID}" \
                "Name=tag-key,Values=kubernetes.io/cluster/${_target}-?????" \
      --query 'SecurityGroups[].GroupId' --output text \
      --region "$AWS_REGION" 2>/dev/null || echo "")
  if [[ -n "$INSTALLER_SGS" ]]; then
    sleep 10
    for sg in $INSTALLER_SGS; do
      echo "  → Deleting Security Group: $sg"
      aws ec2 describe-security-groups --group-ids "$sg" --region "$AWS_REGION" \
          --query 'SecurityGroups[0].IpPermissions' --output json 2>/dev/null | \
        jq -c '.[]?' | while read -r rule; do
          aws ec2 revoke-security-group-ingress --group-id "$sg" \
              --ip-permissions "$rule" --region "$AWS_REGION" 2>/dev/null || true
        done || true
      aws ec2 delete-security-group --group-id "$sg" --region "$AWS_REGION" 2>/dev/null || true
    done
  else
    echo "  ✓ No installer Security Groups to clean"
  fi

  #==================================================
  # 5. Route53: solo record *.<cluster>.<base_domain>. (non gli altri slot)
  #==================================================
  echo ""
  echo "==> Cleaning Route53 DNS records"
  local _zid _recs _rec
  for _zid in "${PUBLIC_HOSTED_ZONE_ID:-}" "${PRIVATE_HOSTED_ZONE_ID:-}"; do
    [[ -n "$_zid" ]] || continue
    _recs=$(aws route53 list-resource-record-sets --hosted-zone-id "$_zid" \
        --query "ResourceRecordSets[?Type != 'NS' && Type != 'SOA']" --output json 2>/dev/null || echo "[]")
    echo "$_recs" | jq -c --arg c "$_target" '.[]? | select(.Name | test("(^|\\.)" + $c + "\\."))' | while read -r _rec; do
      aws route53 change-resource-record-sets --hosted-zone-id "$_zid" \
          --change-batch "{\"Changes\":[{\"Action\":\"DELETE\",\"ResourceRecordSet\":$_rec}]}" \
          2>/dev/null || true
    done || true
    echo "  ✓ Zone ${_zid}: record di ${_target} puliti"
  done
fi

#====================================================
# 6. Clean up local files
#====================================================
echo ""
echo "==> Cleaning local installation files"

rm -rf "$INSTALL_DIR"
echo "  ✓ Removed $INSTALL_DIR directory"

#====================================================
# Summary
#====================================================
echo ""
echo "╔═══════════════════════════════════════════════════════╗"
echo "║       Cleanup Complete                                 ║"
echo "╚═══════════════════════════════════════════════════════╝"
echo ""
echo "Infrastructure (VPC, subnets, NAT, etc.) has been preserved."
echo "Only cluster-specific resources have been removed."
echo ""
echo "Infrastructure (VPC, subnets, bastion) has been preserved."
echo ""
_bkn="$(sno_bastion_key_name)"
echo "To retry:"
echo "  • Laptop: ./rosa_hcp.sh → menu 7 → 4 (deploy slot CLUSTER_NAME=${CLUSTER_NAME})"
echo "  • Bastion: ssh -i ${SNO_DIR}/${_bkn}.pem ec2-user@${BASTION_PUBLIC_IP:-<BASTION_IP>}"
echo ""
echo "Full teardown: ./rosa_hcp.sh → menu 7 → 6 (Cleanup)"

}

sno_troubleshoot() {
  cd "$SNO_DIR" || return 1
#====================================================
# Troubleshooting script for SNO installation issues
#====================================================

if [[ ! -f "${SNO_DIR}/sno.env" ]]; then
    echo "ERROR: sno.env not found!"
    return 1
fi

sno_safe_source_sno_env

echo "╔═══════════════════════════════════════════════════════╗"
echo "║       SNO Installation Troubleshooting                ║"
echo "╚═══════════════════════════════════════════════════════╝"
echo ""

#====================================================
# 1. Check VPC and DNS Configuration
#====================================================
echo "==> Checking VPC Configuration"
echo ""

VPC_DNS_SUPPORT=$(aws ec2 describe-vpc-attribute \
    --vpc-id "$VPC_ID" \
    --attribute enableDnsSupport \
    --query 'EnableDnsSupport.Value' \
    --output text \
    --region "$AWS_REGION")

VPC_DNS_HOSTNAMES=$(aws ec2 describe-vpc-attribute \
    --vpc-id "$VPC_ID" \
    --attribute enableDnsHostnames \
    --query 'EnableDnsHostnames.Value' \
    --output text \
    --region "$AWS_REGION")

if [[ "$VPC_DNS_SUPPORT" == "true" ]]; then
    echo "  ✓ DNS Support: Enabled"
else
    echo "  ✗ DNS Support: DISABLED (THIS IS A PROBLEM!)"
fi

if [[ "$VPC_DNS_HOSTNAMES" == "true" ]]; then
    echo "  ✓ DNS Hostnames: Enabled"
else
    echo "  ✗ DNS Hostnames: DISABLED (THIS IS A PROBLEM!)"
fi

#====================================================
# 2. Check Route53 Hosted Zones
#====================================================
echo ""
echo "==> Checking Route53 Hosted Zones"
echo ""

# Public zone
if [[ -n "${PUBLIC_HOSTED_ZONE_ID:-}" ]]; then
    PUBLIC_ZONE_INFO=$(aws route53 get-hosted-zone \
        --id "$PUBLIC_HOSTED_ZONE_ID" \
        --query 'HostedZone.[Name,Config.PrivateZone]' \
        --output text 2>/dev/null || echo "ERROR")
    
    if [[ "$PUBLIC_ZONE_INFO" != "ERROR" ]]; then
        echo "  ✓ Public Zone: $PUBLIC_HOSTED_ZONE_ID"
        echo "    Name: $(echo $PUBLIC_ZONE_INFO | awk '{print $1}')"
        echo "    Private: $(echo $PUBLIC_ZONE_INFO | awk '{print $2}')"
    else
        echo "  ✗ Public Zone: NOT FOUND!"
    fi
else
    echo "  ✗ PUBLIC_HOSTED_ZONE_ID not set in sno.env"
fi

# Private zone
if [[ -n "${PRIVATE_HOSTED_ZONE_ID:-}" ]]; then
    PRIVATE_ZONE_INFO=$(aws route53 get-hosted-zone \
        --id "$PRIVATE_HOSTED_ZONE_ID" \
        --query 'HostedZone.[Name,Config.PrivateZone]' \
        --output text 2>/dev/null || echo "ERROR")
    
    if [[ "$PRIVATE_ZONE_INFO" != "ERROR" ]]; then
        echo "  ✓ Private Zone: $PRIVATE_HOSTED_ZONE_ID"
        echo "    Name: $(echo $PRIVATE_ZONE_INFO | awk '{print $1}')"
        echo "    Private: $(echo $PRIVATE_ZONE_INFO | awk '{print $2}')"
        
        # Check VPC association
        ZONE_VPC=$(aws route53 get-hosted-zone \
            --id "$PRIVATE_HOSTED_ZONE_ID" \
            --query 'VPCs[0].VPCId' \
            --output text 2>/dev/null || echo "none")
        
        if [[ "$ZONE_VPC" == "$VPC_ID" ]]; then
            echo "    ✓ Associated with VPC: $VPC_ID"
        else
            echo "    ✗ VPC Association: WRONG! (associated with $ZONE_VPC, should be $VPC_ID)"
        fi
    else
        echo "  ✗ Private Zone: NOT FOUND!"
    fi
else
    echo "  ✗ PRIVATE_HOSTED_ZONE_ID not set in sno.env"
fi

#====================================================
# 3. Check Subnet Configuration
#====================================================
echo ""
echo "==> Checking Subnet Configuration"
echo ""

# Public subnet
PUBLIC_SUBNET_INFO=$(aws ec2 describe-subnets \
    --subnet-ids "$PUBLIC_SUBNET_ID" \
    --query 'Subnets[0].[AvailabilityZone,CidrBlock,MapPublicIpOnLaunch]' \
    --output text \
    --region "$AWS_REGION" 2>/dev/null || echo "ERROR")

if [[ "$PUBLIC_SUBNET_INFO" != "ERROR" ]]; then
    echo "  ✓ Public Subnet: $PUBLIC_SUBNET_ID"
    echo "    AZ: $(echo $PUBLIC_SUBNET_INFO | awk '{print $1}')"
    echo "    CIDR: $(echo $PUBLIC_SUBNET_INFO | awk '{print $2}')"
else
    echo "  ✗ Public Subnet: NOT FOUND!"
fi

# Private subnet
for s in $PRIVATE_SUBNET_IDS; do
    PRIVATE_SUBNET_INFO=$(aws ec2 describe-subnets \
        --subnet-ids "$s" \
        --query 'Subnets[0].[AvailabilityZone,CidrBlock]' \
        --output text \
        --region "$AWS_REGION" 2>/dev/null || echo "ERROR")
    
    if [[ "$PRIVATE_SUBNET_INFO" != "ERROR" ]]; then
        echo "  ✓ Private Subnet: $s"
        echo "    AZ: $(echo $PRIVATE_SUBNET_INFO | awk '{print $1}')"
        echo "    CIDR: $(echo $PRIVATE_SUBNET_INFO | awk '{print $2}')"
    else
        echo "  ✗ Private Subnet: NOT FOUND!"
    fi
done

#====================================================
# 4. Check NAT Gateway
#====================================================
echo ""
echo "==> Checking NAT Gateway"
echo ""

if [[ -n "${NAT_GW_ID:-}" ]]; then
    NAT_STATE=$(aws ec2 describe-nat-gateways \
        --nat-gateway-ids "$NAT_GW_ID" \
        --query 'NatGateways[0].State' \
        --output text \
        --region "$AWS_REGION" 2>/dev/null || echo "ERROR")
    
    if [[ "$NAT_STATE" == "available" ]]; then
        echo "  ✓ NAT Gateway: $NAT_GW_ID (available)"
    else
        echo "  ✗ NAT Gateway: $NAT_STATE"
    fi
else
    echo "  ✗ NAT_GW_ID not set"
fi

#====================================================
# 5. Check for existing SNO instances
#====================================================
echo ""
echo "==> Checking for SNO Instances"
echo ""

# Bootstrap
BOOTSTRAP_INSTANCES=$(aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=*${CLUSTER_NAME}*bootstrap*" \
              "Name=instance-state-name,Values=running,pending,stopping,stopped" \
    --query 'Reservations[].Instances[].[InstanceId,State.Name,PrivateIpAddress,PublicIpAddress]' \
    --output text \
    --region "$AWS_REGION" 2>/dev/null || echo "")

if [[ -n "$BOOTSTRAP_INSTANCES" ]]; then
    echo "  Bootstrap instances found:"
    echo "$BOOTSTRAP_INSTANCES" | while read -r line; do
        echo "    $line"
    done
else
    echo "  No bootstrap instances found"
fi

# Master
MASTER_INSTANCES=$(aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=*${CLUSTER_NAME}*master*" \
              "Name=instance-state-name,Values=running,pending,stopping,stopped" \
    --query 'Reservations[].Instances[].[InstanceId,State.Name,PrivateIpAddress,PublicIpAddress]' \
    --output text \
    --region "$AWS_REGION" 2>/dev/null || echo "")

if [[ -n "$MASTER_INSTANCES" ]]; then
    echo ""
    echo "  Master instances found:"
    echo "$MASTER_INSTANCES" | while read -r line; do
        echo "    $line"
    done
else
    echo ""
    echo "  No master instances found"
fi

#====================================================
# 6. Check Load Balancers
#====================================================
echo ""
echo "==> Checking Load Balancers"
echo ""

# Classic Load Balancers (for API)
CLB_COUNT=$(aws elb describe-load-balancers \
    --query "LoadBalancerDescriptions[?contains(LoadBalancerName, '${CLUSTER_NAME}')] | length(@)" \
    --output text \
    --region "$AWS_REGION" 2>/dev/null || echo "0")

if [[ "$CLB_COUNT" -gt 0 ]]; then
    echo "  Found $CLB_COUNT Classic Load Balancer(s)"
    aws elb describe-load-balancers \
        --query "LoadBalancerDescriptions[?contains(LoadBalancerName, '${CLUSTER_NAME}')].[LoadBalancerName,DNSName]" \
        --output text \
        --region "$AWS_REGION" | while read -r name dns; do
        echo "    $name -> $dns"
    done
else
    echo "  No Classic Load Balancers found"
fi

# Application Load Balancers (for apps)
ALB_COUNT=$(aws elbv2 describe-load-balancers \
    --query "LoadBalancers[?contains(LoadBalancerName, '${CLUSTER_NAME}')] | length(@)" \
    --output text \
    --region "$AWS_REGION" 2>/dev/null || echo "0")

if [[ "$ALB_COUNT" -gt 0 ]]; then
    echo ""
    echo "  Found $ALB_COUNT Application Load Balancer(s)"
    aws elbv2 describe-load-balancers \
        --query "LoadBalancers[?contains(LoadBalancerName, '${CLUSTER_NAME}')].[LoadBalancerName,DNSName]" \
        --output text \
        --region "$AWS_REGION" | while read -r name dns; do
        echo "    $name -> $dns"
    done
else
    echo ""
    echo "  No Application Load Balancers found"
fi

#====================================================
# 7. Check Route53 DNS Records
#====================================================
echo ""
echo "==> Checking Route53 DNS Records in Public Zone"
echo ""

if [[ -n "${PUBLIC_HOSTED_ZONE_ID:-}" ]]; then
    RECORD_COUNT=$(aws route53 list-resource-record-sets \
        --hosted-zone-id "$PUBLIC_HOSTED_ZONE_ID" \
        --query 'ResourceRecordSets | length(@)' \
        --output text 2>/dev/null || echo "0")
    
    echo "  Total records in public zone: $RECORD_COUNT"
    
    # Check for API record
    API_RECORD=$(aws route53 list-resource-record-sets \
        --hosted-zone-id "$PUBLIC_HOSTED_ZONE_ID" \
        --query "ResourceRecordSets[?Name=='api.${CLUSTER_NAME}.${BASE_DOMAIN}.']" \
        --output json 2>/dev/null || echo "[]")
    
    if [[ "$API_RECORD" != "[]" ]]; then
        echo "  ✓ API record exists: api.${CLUSTER_NAME}.${BASE_DOMAIN}"
    else
        echo "  ✗ API record NOT found: api.${CLUSTER_NAME}.${BASE_DOMAIN}"
    fi
fi

#====================================================
# 8. Check Installation Logs
#====================================================
echo ""
echo "==> Checking Installation Logs"
echo ""

if [[ -f ./sno-install/.openshift_install.log ]]; then
    echo "  Installation log exists"
    
    # Check for common errors
    if grep -q "no such host" ./sno-install/.openshift_install.log; then
        echo "  ✗ DNS resolution errors found"
    fi
    
    if grep -q "timeout" ./sno-install/.openshift_install.log; then
        echo "  ✗ Timeout errors found"
    fi
    
    if grep -q "Bootstrap failed" ./sno-install/.openshift_install.log; then
        echo "  ✗ Bootstrap failure detected"
    fi
    
    # Last few lines
    echo ""
    echo "  Last 10 lines of install log:"
    tail -10 ./sno-install/.openshift_install.log | sed 's/^/    /'
else
    echo "  No installation log found"
fi

#====================================================
# Summary and Recommendations
#====================================================
echo ""
echo "╔═══════════════════════════════════════════════════════╗"
echo "║       Recommendations                                  ║"
echo "╚═══════════════════════════════════════════════════════╝"
echo ""

# Check for common issues
ISSUES_FOUND=0

if [[ "$VPC_DNS_SUPPORT" != "true" || "$VPC_DNS_HOSTNAMES" != "true" ]]; then
    echo "⚠️  VPC DNS settings are incorrect"
    echo "   Fix with: aws ec2 modify-vpc-attribute --vpc-id $VPC_ID --enable-dns-support"
    echo "            aws ec2 modify-vpc-attribute --vpc-id $VPC_ID --enable-dns-hostnames"
    ISSUES_FOUND=$((ISSUES_FOUND + 1))
fi

if [[ -z "${PUBLIC_HOSTED_ZONE_ID:-}" || -z "${PRIVATE_HOSTED_ZONE_ID:-}" ]]; then
    echo "⚠️  Route53 hosted zones not properly configured"
    echo "   Re-run: ./rosa_hcp.sh → menu 7 → 2 (network)"
    ISSUES_FOUND=$((ISSUES_FOUND + 1))
fi

if [[ "$NAT_STATE" != "available" ]]; then
    echo "⚠️  NAT Gateway is not available"
    echo "   Status: $NAT_STATE"
    ISSUES_FOUND=$((ISSUES_FOUND + 1))
fi

if [[ $ISSUES_FOUND -eq 0 ]]; then
    echo "✅ No obvious configuration issues found"
    echo ""
    echo "If install still fails:"
    echo "  1) ./rosa_hcp.sh → menu 7 → 8 (clear failed install)"
    echo "  2) ./rosa_hcp.sh → menu 7 → 3 or 4 (re-deploy)"
    _bkn="$(sno_bastion_key_name)"
    [[ -n "${BASTION_PUBLIC_IP:-}" ]] && \
      echo "  Bastion log: ssh -i ${SNO_DIR}/${_bkn}.pem ec2-user@${BASTION_PUBLIC_IP} tail -f ~/${CLUSTER_NAME}/.openshift_install.log"
else
    echo ""
    echo "❌ Found $ISSUES_FOUND issue(s) that need to be fixed"
fi

echo ""
echo "For detailed logs, check:"
echo "  ./sno-install/.openshift_install.log"
echo "  ./sno-install/log-bundle-*.tar.gz"

}

# Bastion entry (also: rosa_hcp.sh sno-bastion-install-tools)
sno_bastion_install_tools() {
[[ -f ~/sno.env ]] && sno_bastion_scrub_before_source ~/sno.env
local OCP_CLIENT_BASE
OCP_CLIENT_BASE=$(sno_openshift_clients_mirror_base)

echo "==> Checking jq..."
if ! command -v jq &>/dev/null; then
    sudo dnf install -y jq
fi
echo "  ✓ jq $(jq --version)"

echo "==> Checking AWS CLI..."
if ! command -v aws &>/dev/null; then
    sudo dnf install -y aws-cli
fi
echo "  ✓ aws $(aws --version)"

echo "==> Installing openshift-install..."
if [[ -n "${OPENSHIFT_VERSION:-}" ]]; then
    echo "  → mirror ocp/${OPENSHIFT_VERSION} (allineato a SNO release pin)"
else
    echo "  → mirror ocp/stable (nessun pin in sno.env)"
fi
curl -fL -O "${OCP_CLIENT_BASE}/openshift-install-linux.tar.gz"
tar -xzf openshift-install-linux.tar.gz
chmod +x openshift-install
sudo mv openshift-install /usr/local/bin/
rm -f openshift-install-linux.tar.gz
echo "  ✓ openshift-install $(openshift-install version | head -1 || true)"

echo "==> Installing oc CLI..."
curl -fL -O "${OCP_CLIENT_BASE}/openshift-client-linux.tar.gz"
tar -xzf openshift-client-linux.tar.gz
chmod +x oc kubectl
sudo mv oc kubectl /usr/local/bin/
rm -f openshift-client-linux.tar.gz
echo "  ✓ oc $(oc version --client 2>/dev/null | head -1 || true)"

echo "==> Installing rosa CLI..."
curl -LO https://mirror.openshift.com/pub/openshift-v4/clients/rosa/latest/rosa-linux.tar.gz
tar -xzf rosa-linux.tar.gz
chmod +x rosa
sudo mv rosa /usr/local/bin/
rm rosa-linux.tar.gz
echo "  ✓ rosa $(rosa version 2>/dev/null)"

}

# Zona pubblica già delegata. Non crea la hosted zone: senza delega al registrar il nome non risolve da internet.
sno_lookup_public_hosted_zone() {
  local domain="$1" zid
  zid=$(aws route53 list-hosted-zones --output json 2>/dev/null | jq -r --arg n "${domain}." \
    '.HostedZones[]? | select(.Name==$n and .Config.PrivateZone==false) | .Id' | head -1 | awk -F/ '{print $NF}' || true)
  [[ -n "$zid" && "$zid" != "null" ]] || return 1
  echo "$zid"
}

# Normalizza un nome di dominio e verifica che esista già una hosted zone pubblica delegabile.
sno_prompt_delegated_domain() {
  local _prompt="$1" domain zid
  read -r -p "$_prompt" domain </dev/tty || return 1
  domain=$(echo "$domain" | tr '[:upper:]' '[:lower:]' | sed 's/^[.]*//; s/[.]*$//')
  [[ "$domain" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] || {
    option_picked "Dominio non valido: ${domain}"
    return 1
  }
  zid=$(sno_lookup_public_hosted_zone "$domain") || {
    option_picked "Nessuna hosted zone pubblica per ${domain}. Creala in Route53 e delega i name server dal registrar, poi riprova."
    return 1
  }
  SNO_PROMPTED_DOMAIN="$domain"
  SNO_PROMPTED_ZONE_ID="$zid"
}

# Deploy: 1 privato (bastion) oppure 2 una zampa pubblica + una privata, un solo ingress di default pubblico.
sno_prompt_public_ingress() {
  local choice
  [[ "${SNO_UNATTENDED:-}" == yes ]] && return 0
  [[ -f "${SNO_DIR}/sno.env" ]] || return 0
  sno_safe_source_sno_env
  if [[ -z "${SNO_PRIVATE_BASE_DOMAIN:-}" && -n "${BASE_DOMAIN:-}" ]]; then
    sno_env_set_key SNO_PRIVATE_BASE_DOMAIN "$BASE_DOMAIN"
    sno_env_set_key SNO_PRIVATE_HOSTED_ZONE_ID "${HOSTED_ZONE_ID:-}"
    sno_env_set_key SNO_PRIVATE_PUBLIC_ZONE_ID "${PUBLIC_HOSTED_ZONE_ID:-}"
  fi
  echo ""
  echo "SNO placement (the VPC already has a public subnet and a private subnet):"
  echo "  1) Private (default) — *.sno.internal, laptop via bastion"
  echo "  2) Public + private, one public ingress — node in the private subnet, default router on the public NLB (ROSA-style)"
  if [[ "${SNO_PUBLISH:-}" == External && -n "${BASE_DOMAIN:-}" ]]; then
    echo "  Current: public ingress on *.apps.<cluster>.${BASE_DOMAIN}"
  fi
  read -r -p "Choose [1/2] (default 1): " choice </dev/tty || choice=1
  choice="${choice:-1}"
  case "$choice" in
    2)
      sno_safe_source_sno_env
      sno_prompt_delegated_domain "Public Route53 zone for the cluster base domain (already delegated, e.g. lab.example.com): " || return 1
      sno_env_set_key BASE_DOMAIN "$SNO_PROMPTED_DOMAIN"
      sno_env_set_key HOSTED_ZONE_ID "$SNO_PROMPTED_ZONE_ID"
      sno_env_set_key PUBLIC_HOSTED_ZONE_ID "$SNO_PROMPTED_ZONE_ID"
      sno_env_set_key SNO_PUBLISH External
      sno_env_set_key SNO_PUBLIC_INGRESS no
      echo "  Node: private subnet. One public ingress: *.apps.<cluster>.${SNO_PROMPTED_DOMAIN}"
      echo "  Console: https://console-openshift-console.apps.<cluster>.${SNO_PROMPTED_DOMAIN}"
      echo "  A second ingress is menu 7 → 9, after the cluster exists."
      ;;
    *)
      sno_safe_source_sno_env
      sno_env_set_key SNO_PUBLISH Private
      sno_env_set_key SNO_PUBLIC_INGRESS no
      if [[ -n "${SNO_PRIVATE_BASE_DOMAIN:-}" ]]; then
        sno_env_set_key BASE_DOMAIN "$SNO_PRIVATE_BASE_DOMAIN"
        [[ -n "${SNO_PRIVATE_HOSTED_ZONE_ID:-}" ]] && sno_env_set_key HOSTED_ZONE_ID "$SNO_PRIVATE_HOSTED_ZONE_ID"
        [[ -n "${SNO_PRIVATE_PUBLIC_ZONE_ID:-}" ]] && sno_env_set_key PUBLIC_HOSTED_ZONE_ID "$SNO_PRIVATE_PUBLIC_ZONE_ID"
      fi
      echo "  Private only ($(sno_env_get BASE_DOMAIN 2>/dev/null || echo sno.internal))"
      ;;
  esac
  return 0
}

sno_env_get() {
  grep "^${1}=" "${SNO_DIR}/sno.env" 2>/dev/null | tail -1 | cut -d= -f2-
}

# Menu 7 → 9. Non cambia l'ingress di default: aggiunge un router in più su un dominio diverso.
sno_menu_public_ingress() {
  local c SSH_OPTS SNO_SCRIPT_BNAME applied=0
  cd "$SNO_DIR" || return 1
  [[ -f sno.env ]] || { option_picked "Manca sno.env — prima menu 7 → 2 (rete)"; return 1; }
  sno_safe_source_sno_env
  echo ""
  echo "Second ingress, after the cluster is up. The default router stays as installed."
  echo "  Default apps domain: *.apps.<cluster>.${BASE_DOMAIN:-sno.internal}"
  sno_prompt_delegated_domain "Route53 zone for this extra ingress (must not be the default apps domain): " || return 1
  if [[ "$SNO_PROMPTED_DOMAIN" == "${BASE_DOMAIN:-}" ]]; then
    option_picked "Quel dominio è già il base domain del cluster. Il secondo ingress vuole una zona diversa."
    return 1
  fi
  sno_env_set_key SNO_PUBLIC_INGRESS yes
  sno_env_set_key SNO_PUBLIC_INGRESS_DOMAIN "$SNO_PROMPTED_DOMAIN"
  sno_env_set_key SNO_PUBLIC_INGRESS_ZONE_ID "$SNO_PROMPTED_ZONE_ID"
  echo "  Secondo ingress: *.apps.<cluster>.${SNO_PROMPTED_DOMAIN}"
  [[ -n "${BASTION_PUBLIC_IP:-}" ]] || {
    echo "Bastion non ancora pronto: il valore è in sno.env, applica 7 → 9 quando il cluster è SNO_READY."
    return 0
  }
  printf "Applicare ora ai cluster già installati? "
  ui_confirm_yes_no "[y/N] " || return 0
  sno_upload_to_bastion || return 1
  SSH_OPTS=$(sno_bastion_ssh_opts)
  SNO_SCRIPT_BNAME=$(basename "${ROSA_SCRIPT_SELF}")
  while IFS= read -r c; do
    [[ -n "$c" ]] || continue
    sno_cluster_ready_flag "$c" || continue
    echo "==> Secondo ingress su ${c}"
    if ssh $SSH_OPTS "ec2-user@${BASTION_PUBLIC_IP}" \
        "bash ~/${SNO_SCRIPT_BNAME} sno-bastion-public-ingress ${c}"; then
      applied=$((applied + 1))
    else
      option_picked "Secondo ingress non applicato su ${c}"
    fi
  done < <(sno_cluster_names_for_display)
  [[ "$applied" -gt 0 ]] && echo "Applicato su ${applied} cluster."
  [[ "$applied" -eq 0 ]] && echo "Nessun cluster SNO_READY."
  return 0
}

# Sul bastion, dopo l'install (o da menu 7 → 9). API resta privata; questo è il secondo router.
sno_bastion_ensure_public_ingress() {
  local cname="${1:-}" _env apps nlb nlb_zone batch i host
  _env="${SNO_ENV_FILE:-$HOME/sno.env}"
  [[ -f "$_env" ]] || { echo "ERROR: env not found: $_env"; return 1; }
  sno_bastion_scrub_before_source "$_env"
  [[ -n "$cname" ]] && CLUSTER_NAME="$cname"
  [[ "${SNO_PUBLIC_INGRESS:-no}" == yes ]] || return 0
  : "${SNO_PUBLIC_INGRESS_DOMAIN:?ERROR: SNO_PUBLIC_INGRESS_DOMAIN not set}"
  : "${SNO_PUBLIC_INGRESS_ZONE_ID:?ERROR: SNO_PUBLIC_INGRESS_ZONE_ID not set}"
  : "${CLUSTER_NAME:?ERROR: CLUSTER_NAME not set}"
  : "${AWS_REGION:?ERROR: AWS_REGION not set}"
  : "${PUBLIC_SUBNET_ID:?ERROR: PUBLIC_SUBNET_ID not set}"
  apps="apps.${CLUSTER_NAME}.${SNO_PUBLIC_INGRESS_DOMAIN}"
  echo ""
  echo "==> Second public ingress for ${CLUSTER_NAME}"
  echo "    domain: *.${apps}"
  aws ec2 create-tags --region "$AWS_REGION" --resources "$PUBLIC_SUBNET_ID" \
    --tags "Key=kubernetes.io/cluster/${CLUSTER_NAME},Value=shared" \
           "Key=kubernetes.io/role/elb,Value=1"
  export KUBECONFIG="${HOME}/${CLUSTER_NAME}/auth/kubeconfig"
  [[ -f "$KUBECONFIG" ]] || { echo "ERROR: kubeconfig missing: $KUBECONFIG"; return 1; }
  oc apply -f - <<EOF
apiVersion: operator.openshift.io/v1
kind: IngressController
metadata:
  name: public
  namespace: openshift-ingress-operator
spec:
  domain: ${apps}
  endpointPublishingStrategy:
    type: LoadBalancerService
    loadBalancer:
      scope: External
      dnsManagementPolicy: Unmanaged
  replicas: 1
  nodePlacement:
    nodeSelector:
      matchLabels:
        node-role.kubernetes.io/worker: ""
    tolerations:
    - key: node-role.kubernetes.io/master
      operator: Exists
      effect: NoSchedule
EOF
  echo "  → Attesa NLB (router-public)..."
  host=""
  for i in $(seq 1 60); do
    host=$(oc -n openshift-ingress get svc router-public \
      -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)
    [[ -n "$host" ]] && break
    sleep 10
  done
  [[ -n "$host" ]] || { echo "ERROR: router-public senza hostname dopo 10 minuti"; return 1; }
  host="${host%.}"
  echo "  ✓ NLB: ${host}"
  nlb_zone=$(aws elbv2 describe-load-balancers --region "$AWS_REGION" \
    --query "LoadBalancers[?DNSName=='${host}'].CanonicalHostedZoneId | [0]" --output text 2>/dev/null || true)
  if [[ -n "$nlb_zone" && "$nlb_zone" != "None" && "$nlb_zone" != "null" ]]; then
    batch=$(jq -n --arg name "*.${apps}" --arg dns "${host}" --arg zid "$nlb_zone" \
      '{Changes:[{Action:"UPSERT",ResourceRecordSet:{Name:$name,Type:"A",AliasTarget:{HostedZoneId:$zid,DNSName:$dns,EvaluateTargetHealth:false}}}]}')
  else
    batch=$(jq -n --arg name "*.${apps}" --arg dns "${host}" \
      '{Changes:[{Action:"UPSERT",ResourceRecordSet:{Name:$name,Type:"CNAME",TTL:60,ResourceRecords:[{Value:$dns}]}}]}')
  fi
  aws route53 change-resource-record-sets --hosted-zone-id "$SNO_PUBLIC_INGRESS_ZONE_ID" \
    --change-batch "$batch" >/dev/null
  echo "  ✓ DNS *.${apps} → ${host}"
  echo "  Esempio: oc create route edge demo --service=demo --hostname=demo.${apps}"
  echo "  L'ingress di default non cambia: *.apps.${CLUSTER_NAME}.${BASE_DOMAIN}"
  return 0
}

# Bastion entry (also: rosa_hcp.sh sno-bastion-create-cluster)
sno_bastion_create_cluster() {
#====================================================
# Load environment variables
#====================================================
umask 077
_sno_env="${SNO_ENV_FILE:-$HOME/sno.env}"
if [[ ! -f "$_sno_env" ]]; then
  echo "ERROR: env not found: $_sno_env"
  echo "Please run network setup first (sno.env on bastion)"
  exit 1
fi
sno_bastion_scrub_before_source "$_sno_env"

#====================================================
# Configuration
#====================================================
# Path to your Red Hat pull secret file (must use $HOME — ~ in quotes is NOT expanded by bash)
PULL_SECRET="${PULL_SECRET:-$HOME/pull-secret.json}"
PULL_SECRET="$(sno_resolve_path "$PULL_SECRET")"

# Installation directory
INSTALL_DIR="./${CLUSTER_NAME}"

#====================================================
# Sanity checks
#====================================================
echo "==> Validating environment"

: "${AWS_REGION:?ERROR: AWS_REGION not set in sno.env}"
: "${CLUSTER_NAME:?ERROR: CLUSTER_NAME not set in sno.env}"
: "${BASE_DOMAIN:?ERROR: BASE_DOMAIN not set in sno.env}"
: "${VPC_ID:?ERROR: VPC_ID not set in sno.env}"
: "${AZ:?ERROR: AZ not set in sno.env}"
: "${PUBLIC_SUBNET_ID:?ERROR: PUBLIC_SUBNET_ID not set in sno.env}"
: "${PRIVATE_SUBNET_IDS:?ERROR: PRIVATE_SUBNET_IDS not set in sno.env}"
: "${HOSTED_ZONE_ID:?ERROR: HOSTED_ZONE_ID not set in sno.env}"

if [[ ! -f "$PULL_SECRET" ]]; then
    echo "ERROR: Pull secret not found: $PULL_SECRET"
    echo ""
    echo "Please download your pull secret from:"
    echo "  https://console.redhat.com/openshift/install/pull-secret"
    echo ""
    echo "Save it as: $PULL_SECRET"
    echo "Or set PULL_SECRET environment variable to the correct path"
    exit 1
fi

# Validate pull secret is valid JSON
if ! jq empty "$PULL_SECRET" 2>/dev/null; then
    echo "ERROR: Pull secret is not valid JSON: $PULL_SECRET"
    exit 1
fi

echo "  ✓ All required variables present"
echo "  ✓ Pull secret found and valid"

#====================================================
# Tag subnets for OpenShift
#====================================================
echo ""
echo "==> Tagging subnets for OpenShift"
sno_tag_subnets_for_openshift_install

#====================================================
# SSH Key Pair (EC2)
#====================================================
echo ""
echo "==> Setting up SSH key pair"

KEY_NAME="key-${CLUSTER_NAME}"
KEY_FILE="./${KEY_NAME}.pem"
KEY_PUB_FILE="${KEY_FILE}.pub"

if aws ec2 describe-key-pairs --key-names "$KEY_NAME" --region "$AWS_REGION" >/dev/null 2>&1; then
    echo "  ✓ Key pair already exists in AWS: $KEY_NAME"
    if [[ ! -f "$KEY_FILE" ]]; then
        echo "  → Local key missing on bastion; deleting stale AWS key pair and creating a new one"
        aws ec2 delete-key-pair --key-name "$KEY_NAME" --region "$AWS_REGION" || true
        aws ec2 create-key-pair \
            --key-name "$KEY_NAME" \
            --query 'KeyMaterial' \
            --output text \
            --region "$AWS_REGION" > "$KEY_FILE"
        chmod 400 "$KEY_FILE"
        ssh-keygen -y -f "$KEY_FILE" > "$KEY_PUB_FILE"
        echo "  ✓ New key pair saved to $KEY_FILE"
    elif [[ ! -f "$KEY_PUB_FILE" ]]; then
    # Check if we have the public key locally, generate if missing
        if [[ ! -f "$KEY_FILE" ]]; then
            echo "ERROR: Private key file not found: $KEY_FILE"
            echo "Cannot generate public key without private key."
            exit 1
        fi
        echo "  → Generating public key from private key"
        ssh-keygen -y -f "$KEY_FILE" > "$KEY_PUB_FILE"
        echo "  ✓ Public key generated: $KEY_PUB_FILE"
    fi
else
    echo "  → Creating new key pair: $KEY_NAME"
    aws ec2 create-key-pair \
        --key-name "$KEY_NAME" \
        --query 'KeyMaterial' \
        --output text \
        --region "$AWS_REGION" > "$KEY_FILE"
    
    chmod 400 "$KEY_FILE"
    
    # Extract public key from private key
    echo "  → Generating public key from private key"
    ssh-keygen -y -f "$KEY_FILE" > "$KEY_PUB_FILE"
    echo "  ✓ Key pair created and saved"
fi

#====================================================
# Verify hosted zone
#====================================================
echo ""
echo "==> Verifying Route53 hosted zone"
echo "  Using hosted zone: $HOSTED_ZONE_ID"

# Verify the zone exists
if ! aws route53 get-hosted-zone --id "$HOSTED_ZONE_ID" --region "$AWS_REGION" >/dev/null 2>&1; then
    echo "ERROR: Hosted zone $HOSTED_ZONE_ID not found"
    exit 1
fi

echo "  ✓ Hosted zone verified"

#====================================================
# Create install-config.yaml
#====================================================
echo ""
echo "==> Creating install-config.yaml"

if pgrep -f "openshift-install.*${CLUSTER_NAME}" >/dev/null 2>&1; then
    echo "ERROR: openshift-install already running for ${CLUSTER_NAME} — abort (no destroy; wait for completion)"
    exit 1
fi
if [[ -f "${INSTALL_DIR}/metadata.json" ]]; then
    echo "  → Found previous install attempt in ${INSTALL_DIR}; running openshift-install destroy"
    openshift-install destroy cluster --dir="${INSTALL_DIR}" --log-level=warning || true
    rm -rf "${INSTALL_DIR}"
fi

# Create installation directory
mkdir -p "$INSTALL_DIR"

# Read the SSH public key content
SSH_PUBLIC_KEY=$(cat "$KEY_PUB_FILE")

# Read pull secret and format as compact JSON
PULL_SECRET_JSON=$(jq -c . < "$PULL_SECRET")

# Convert PRIVATE_SUBNET_IDS space-separated string into YAML list
PRIVATE_SUBNETS_YAML=""
for s in $PRIVATE_SUBNET_IDS; do
    PRIVATE_SUBNETS_YAML+="      - ${s}"$'
'
done

# Entrambi i subnet: il nodo va in privata, l'NLB dell'unico ingress di default in pubblica.
# SNO_PUBLISH=External è il modello ROSA su rete pubblica. Il default storico non scrive publish.
SNO_PUBLISH_LINE=""
SNO_SUBNET_BLOCK="      - ${PUBLIC_SUBNET_ID}
${PRIVATE_SUBNETS_YAML}"
if [[ "${SNO_PUBLISH:-}" == External ]]; then
    SNO_PUBLISH_LINE="publish: External"
    echo "  → publish=External: un ingress pubblico sull'NLB, nodo nella subnet privata"
fi

# Build install-config.yaml
cat > "${INSTALL_DIR}/install-config.yaml" <<EOF
apiVersion: v1
baseDomain: ${BASE_DOMAIN}
${SNO_PUBLISH_LINE}
metadata:
  name: ${CLUSTER_NAME}
platform:
  aws:
    region: ${AWS_REGION}
    subnets:
${SNO_SUBNET_BLOCK}
compute:
  - name: worker
    replicas: 0
controlPlane:
  name: master
  replicas: 1
  platform:
    aws:
      type: ${SNO_INSTANCE_TYPE:-r6i.xlarge}
networking:
  networkType: OVNKubernetes
pullSecret: '${PULL_SECRET_JSON}'
sshKey: '${SSH_PUBLIC_KEY}'
fips: false
EOF

echo "  ✓ install-config.yaml created"
echo ""
echo "Configuration:"
# pullSecret e sshKey oscurati: niente segreti in terminale / <cluster>.install.log
sed -E "s/^(pullSecret:).*/\\1 '<redacted>'/; s/^(sshKey:).*/\\1 '<redacted>'/" "${INSTALL_DIR}/install-config.yaml"
echo ""

# Backup the install-config.yaml (installer will consume it)
cp "${INSTALL_DIR}/install-config.yaml" "${INSTALL_DIR}/install-config.yaml.backup"
echo "  ✓ Backup saved to: ${INSTALL_DIR}/install-config.yaml.backup"

#====================================================
# Run OpenShift SNO installer
#====================================================
echo ""
echo "==> Running OpenShift SNO installer"
echo "    This will take 30-45 minutes..."
echo ""

sno_apply_openshift_install_release_override
openshift-install create cluster --dir="${INSTALL_DIR}" --log-level=info

#====================================================
# Post-installation
#====================================================
echo ""
echo "=============================================="
echo "✓ OpenShift SNO installation complete!"
echo "=============================================="
echo ""

if [[ -f "${INSTALL_DIR}/auth/kubeadmin-password" ]]; then
    API_URL="https://api.${CLUSTER_NAME}.${BASE_DOMAIN}:6443"

    echo "Credentials:"
    echo "  Username : kubeadmin"
    echo "  Password : (non stampata) cat ~/${CLUSTER_NAME}/auth/kubeadmin-password"
    echo ""
    echo "=============================================="
    echo "How to connect"
    echo "=============================================="
    echo ""
    echo "  1) From your laptop, SSH to the bastion:"
    echo ""
    echo "     ssh -i ./$(sno_bastion_key_name).pem ec2-user@${BASTION_PUBLIC_IP:-<BASTION_IP>}"
    echo ""
    echo "  2) Once on the bastion, connect to the cluster:"
    echo ""
    echo "     export KUBECONFIG=~/${CLUSTER_NAME}/auth/kubeconfig"
    echo "     oc get nodes"
    echo ""
    echo "     oc login ${API_URL} -u kubeadmin -p \"\$(cat ~/${CLUSTER_NAME}/auth/kubeadmin-password)\""
    echo ""
fi

echo "Installation logs: ${INSTALL_DIR}/.openshift_install.log"

}

# Bastion entry (also: rosa_hcp.sh sno-bastion-add-cluster)
sno_bastion_add_cluster() {
#====================================================
# Load environment
#====================================================
if [[ ! -f ~/sno.env ]]; then
  echo "ERROR: sno.env not found"
  exit 1
fi

sno_bastion_scrub_before_source ~/sno.env

#====================================================
# Configuration
#====================================================
TEMPLATE_INSTALL_CONFIG="./install-config.yaml"
PULL_SECRET="${PULL_SECRET:-$HOME/pull-secret.json}"
PULL_SECRET="$(sno_resolve_path "$PULL_SECRET")"

#====================================================
# Sanity checks
#====================================================
echo "==> Validating environment"

: "${AWS_REGION:?AWS_REGION not set}"
: "${BASE_DOMAIN:?BASE_DOMAIN not set}"

[[ -f "$TEMPLATE_INSTALL_CONFIG" ]] || {
  echo "ERROR: install-config template not found"
  exit 1
}

[[ -f "$PULL_SECRET" ]] || {
  echo "ERROR: pull secret not found"
  exit 1
}

jq empty "$PULL_SECRET" >/dev/null || {
  echo "ERROR: pull secret is not valid JSON"
  exit 1
}

#====================================================
# Determine next cluster name (sno-clusterN)
#====================================================
echo "==> Determining next cluster name"

MAX_ID=0
for d in sno-cluster*; do
  [[ -d "$d" ]] || continue
  n=$(echo "$d" | sed 's/sno-cluster//')
  [[ "$n" =~ ^[0-9]+$ ]] && (( n > MAX_ID )) && MAX_ID=$n
done

NEXT_ID=$((MAX_ID + 1))
CLUSTER_NAME="sno-cluster${NEXT_ID}"
INSTALL_DIR="${CLUSTER_NAME}/sno-install"

echo "  ✓ New cluster: ${CLUSTER_NAME}"
echo "  ✓ Install dir: ${INSTALL_DIR}"

#====================================================
# Prepare directories
#====================================================
mkdir -p "$INSTALL_DIR"

#====================================================
# SSH Key Pair
#====================================================
echo ""
echo "==> Creating SSH key pair"

KEY_NAME="key-${CLUSTER_NAME}"
KEY_FILE="${CLUSTER_NAME}/${KEY_NAME}.pem"
KEY_PUB_FILE="${KEY_FILE}.pub"

aws ec2 create-key-pair \
  --key-name "$KEY_NAME" \
  --query 'KeyMaterial' \
  --output text \
  --region "$AWS_REGION" > "$KEY_FILE"

chmod 400 "$KEY_FILE"
ssh-keygen -y -f "$KEY_FILE" > "$KEY_PUB_FILE"

SSH_PUBLIC_KEY=$(cat "$KEY_PUB_FILE")

echo "  ✓ Key pair created: ${KEY_NAME}"

#====================================================
# Prepare install-config.yaml
#====================================================
echo ""
echo "==> Preparing install-config.yaml"

cp "$TEMPLATE_INSTALL_CONFIG" "${INSTALL_DIR}/install-config.yaml"

PULL_SECRET_JSON=$(jq -c . < "$PULL_SECRET")

# Update cluster name
sed -i'' "s/^  name: .*/  name: ${CLUSTER_NAME}/" \
  "${INSTALL_DIR}/install-config.yaml"

# Replace pullSecret block
sed -i'' "/^pullSecret:/,/^[^ ]/c pullSecret: '${PULL_SECRET_JSON}'" \
  "${INSTALL_DIR}/install-config.yaml"

# Append sshKey
cat >> "${INSTALL_DIR}/install-config.yaml" <<EOF

sshKey: '${SSH_PUBLIC_KEY}'
EOF

cp "${INSTALL_DIR}/install-config.yaml" \
   "${INSTALL_DIR}/install-config.yaml.backup"

echo "  ✓ install-config.yaml ready"

#====================================================
# Run installer
#====================================================
echo ""
echo "==> Installing SNO cluster ${CLUSTER_NAME}"
echo "    This will take ~30-45 minutes"
echo ""

sno_apply_openshift_install_release_override
openshift-install create cluster \
  --dir="${INSTALL_DIR}" \
  --log-level=info

#====================================================
# Post-install
#====================================================
echo ""
echo "=============================================="
echo "✓ Cluster ${CLUSTER_NAME} installed"
echo "=============================================="

echo ""
echo "Kubeconfig:"
echo "  export KUBECONFIG=\${PWD}/${INSTALL_DIR}/auth/kubeconfig"

echo ""
echo "Console:"
echo "  https://console-openshift-console.apps.${CLUSTER_NAME}.${BASE_DOMAIN}"

}

# __SNO_MERGED_END__
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# Menu
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
show_menu(){
opt=x
clear
various_checks
stats_notify_once
stats_emit "session" "kind=menu_start"
if [ $CLI_TEST -ne 0 ]; then
option_picked "WARNING: Please install missing CLIs, when in doubt use Option 9 then Option 5 to install all CLIs needed by ROSA ."
sub_menu_CLIs
fi
    normal=$(echo "\033[m")
    menu=$(echo "\033[36m") #Blue
    number=$(echo "\033[33m") #yellow
    bgred=$(echo "\033[41m")
    fgred=$(echo "\033[31m")
#
    echo $SCRIPT_VERSION
#
    printf "\n${menu}**************************************************************${normal}\n"
    printf "\n${menu}*            ROSA (HCP) & SNO on AWS - Installation Menu       *${normal}\n"
    printf "\n${menu}**************************************************************${normal}\n"
    printf "${menu}**${number} 1)${menu} Create Public ROSA (Single-AZ)                 ${normal}\n"
    printf "${menu}**${number} 2)${menu} Create Public ROSA (Multi-Zone)                  ${normal}\n"
    printf "${menu}**${number} 3)${menu} Create Private ROSA (Single-AZ) with Jump Host ${normal}\n"
    printf "${menu}**${number} 4)${menu} Create Public ROSA (Single-AZ) with AWS Graviton (ARM) ${normal}\n"
    printf "${menu}**${number} 5)${menu} Create Public CLASSIC ROSA (Single-AZ)  ${normal}\n"
    printf "${menu}**${number} 6)${menu} LAB: ROSA HCP (hub) + N SNO (create — cleanup in Tools 9) ${normal}\n"
    printf "${menu}**${number} --${menu} --------------------------------------------------------${normal}\n"
    printf "${menu}**${number} 7)${menu} SNO on AWS Menu (Single Node OpenShift)          ${normal}\n"
    printf "${menu}**${number} 8)${menu} TERRAFORM Menu ${normal}\n"
    printf "${menu}**${number} --${menu} --------------------------------------------------------${normal}\n"
    printf "${menu}**${number} 9)${menu} TOOLS Menu ${normal}\n"
    printf "\n${menu}**************************************************************${normal}\n"
#
AWS_REGION=$(aws configure get region 2>/dev/null || true)
CURRENT_VPC=$(aws ec2 describe-vpcs|grep -i VpcId|wc -l || true)
CURRENT_HCP=$(rosa list clusters  2>> /tmp/ciccio |grep -v "No clusters"|grep -v ID|grep -v WARN| wc -l || true)
    echo "Current VPCs: " $CURRENT_VPC
    echo "Current ROSA clusters: " $CURRENT_HCP
    sno_show_status_dashboard
#
    printf "\n${menu}**************************************************************${normal}\n"
    ui_read_menu_choice opt $'\n'"Please enter a menu option (one key) or ${fgred}x${normal} to exit: "

while [ "$opt" != '' ]
    do
    if [ "$opt" = '' ]; then
      Errore;
    else
      stats_emit "menu" "choice=${opt}"
      case "$opt" in
        1) clear;
	    BLOCK_INST;
            option_picked "Option 1 Picked - Installing a Public ROSA (Single-AZ)";
            CHECK_BILLING_ACC
            HCP_Public;
            show_menu;
        ;;
        2) clear;
	    BLOCK_INST;
            option_picked "Option 2 Picked - Installing a Public ROSA (Multi-Zone)";
            CHECK_BILLING_ACC
            set +e
            ( set -e; HCP_Public_MultiAZ )
            _menu_rc=$?
            set -e
            [[ "${_menu_rc}" -eq 0 ]] && exit 0
            option_picked "Installazione Multi-AZ interrotta (codice ${_menu_rc}): leggi il log del cluster in ${INSTALL_DIR}. Le risorse gia' create (VPC, NAT, EIP, ruoli) restano in AWS."
            ui_press_enter "Press ENTER to return to the main menu"
            show_menu;
        ;;
        3) clear;
	    BLOCK_INST;
            option_picked "Option 3 Picked - Installing a Private ROSA (Single-AZ) with Jump Host";
            CHECK_BILLING_ACC
            HCP_Private;
            show_menu;
        ;;
        4) clear;
	    BLOCK_INST;
            option_picked "Option 4 Picked - Public ROSA (Single-AZ) with AWS Graviton2 (ARM)";
            CHECK_BILLING_ACC
            HCP_Public_GRAVITON;
            show_menu;
        ;;
        5) clear;
	    BLOCK_INST;
            option_picked "Option 5 Picked - Installing a Public CLASSIC ROSA cluster (Single-AZ)";
            CHECK_BILLING_ACC
            Classic_Public;
            show_menu;
        ;;
        6) clear;
            BLOCK_INST;
            option_picked "Option 6 — LAB: ROSA HCP hub + N SNO (create)";
            CHECK_BILLING_ACC
            lab_rosa_hub_n_sno || true
            ui_press_enter "Press ENTER to return to the main menu"
            show_menu;
        ;;
        7) clear;
            option_picked "Option 7 Picked - Single Node OpenShift (SNO) on AWS";
            sub_menu_sno;
            show_menu;
        ;;
        8) clear;
	    sub_menu_terraform;
            show_menu;
        ;;
        9) clear;
            option_picked "Option 9 Picked - Tools Menu ";
            sub_menu_tools;
            show_menu;
        ;;

        x)Fine;
        ;;
        \n)exit;
        ;;
        *)clear;
            ui_menu_invalid_choice;
            show_menu;
        ;;
      esac
    fi
done
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# SubMenu Tools
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
sub_menu_tools(){
clear
various_checks
if [ $CLI_TEST -ne 0 ]; then
option_picked "WARNING: Please install missing CLIs, when in doubt use Option 5 to install all CLIs needed by ROSA ."
fi
export sub_tools="x"
    normal=$(echo "\033[m")
    menu=$(echo "\033[36m") #Blue
    number=$(echo "\033[33m") #yellow
    bgred=$(echo "\033[41m")
    fgred=$(echo "\033[31m")
#
    echo $SCRIPT_VERSION
#
    printf "\n${menu}**************************************************************${normal}\n"
    printf "\n${menu}*                     ROSA (HCP) TOOLS Menu                    *${normal}\n"
    printf "\n${menu}**************************************************************${normal}\n"
    printf "${menu}**${number} 1)${menu} Install/Update CLI Menu	       	   ${normal}\n"
    printf "${menu}**${number} --${menu} --------------------------------------------------------${normal}\n"
    printf "${menu}**${number} 2)${menu} Check existing resources in your AWS account ${normal}\n"
    printf "${menu}**${number} 3)${menu} Check available AWS Regions               ${normal}\n"
    printf "${menu}**${number} 4)${menu} Check valid ROSA versions                 ${normal}\n"
    printf "${menu}**${number} --${menu} --------------------------------------------------------${normal}\n"
    printf "${menu}**${number} 5)${menu} Create a Public VPC (SingleAZ)            ${normal}\n"
    printf "${menu}**${number} --${menu} --------------------------------------------------------${normal}\n"
    printf "${menu}**${fgred} 6) Delete a specific ROSA cluster             ${normal}\n"
    printf "${menu}**${fgred} 7) Delete a specific VPC                     ${normal}\n"
    printf "${menu}**${fgred} 8)${menu} ${bgred}Delete EVERYTHING ${normal} ${fgred}(ROSA + SNO/lab + VPCs) ${normal}\n"
    printf "${menu}**${fgred} 9)${menu} LAB cleanup (ROSA hub + N SNO — partial/full) ${normal}\n"
    printf "\n${menu}**************************************************************${normal}\n"
#
#
AWS_REGION=$(aws configure get region 2>/dev/null || true)
CURRENT_VPC=$(aws ec2 describe-vpcs|grep -i VpcId|wc -l || true)
CURRENT_HCP=$(rosa list clusters  2>> /tmp/ciccio |grep -v "No clusters"|grep -v ID|grep -v WARN| wc -l || true)
    echo "Current VPCs: " $CURRENT_VPC
    echo "Current ROSA clusters: " $CURRENT_HCP
    echo "SNO/lab instances (master/bastion tags): " "$(Count_Sno_Lab_Instances)"
    [[ -f "${SNO_DIR}/hub-n-sno-lab.env" ]] && echo "Active hub-n-sno lab file: yes" || true
#
    printf "\n${menu}**************************************************************${normal}\n"
    ui_read_menu_choice sub_tools $'\n'"Please enter a menu option (one key) or ${fgred}x${normal} to exit: "

while [[ "$sub_tools" != '' ]]
    do
 if [[ "$sub_tools" = '' ]]; then
      Errore;
    else
      case "$sub_tools" in
        1) clear;
            option_picked "Option 1 Picked - Install/Update AWS CLI Menu";
            sub_menu_CLIs;
            sub_menu_tools;
        ;;
        2) clear;
            option_picked "Option 2 Picked - Check existing resources in your AWS account ";
            Several_Checks;
            sub_menu_tools;
        ;;
        3) clear;
            option_picked "Option 3 Picked - Check ROSA available Regions ";
            HCP_REGIONS;
            sub_menu_tools;
        ;;
        4) clear;
            option_picked "Option 4 Picked - Check valid ROSA versions ";
            CHECK_ROSA_VERSIONS;
            sub_menu_tools;
        ;;
        5) clear;
	    BLOCK_INST;
            option_picked "Option 5 Picked - Create a Public VPC (SingleAZ) ";
                NOW=$(date +"%y%m%d%H%M")
                CLUSTER_NAME=${1:-gm-$NOW}
                CLUSTER_LOG=$INSTALL_DIR/$CLUSTER_NAME.log
                PREFIX=${2:-$CLUSTER_NAME}
            SingleAZ_VPC;
	    CURRENT_VPC=$(aws ec2 describe-vpcs|grep -i VpcId|wc -l || true)
            sub_menu_tools;
        ;;
        6) clear;
	    BLOCK_INST;
            option_picked "Option 6 Picked - Delete a specific ROSA cluster";
            Delete_One_HCP;
            sub_menu_tools;
        ;;
        7) clear;
	    BLOCK_INST;
            option_picked "Option 7 Picked - Delete a single VPC ";
            Delete_1_VPC;
            sub_menu_tools;
        ;;
        8) clear;
	    BLOCK_INST;
            option_picked "Option 8 Picked - Delete ALL (Clusters, VPCs, etc.)";
            Delete_ALL;
            sub_menu_tools;
        ;;
        9) clear;
            option_picked "LAB cleanup — partial or full (hub-n-sno-lab.env)";
            lab_cleanup_menu || true;
            sub_menu_tools;
        ;;
        x)Fine;
        ;;
        \n)exit;
        ;;
        *)clear;
            ui_menu_invalid_choice;
            sub_menu_tools;
        ;;
      esac
    fi
done
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# SubMenu TERRAFORM
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
sub_menu_terraform(){
clear
#various_checks
#if [ $CLI_TEST -ne 0 ]; then
#option_picked "WARNING: Please install missing CLIs, when in doubt use Option 5 to install all CLIs needed by ROSA ."
#fi
export sub_tools="x"
    normal=$(echo "\033[m")
    menu=$(echo "\033[36m") #Blue
    number=$(echo "\033[33m") #yellow
    bgred=$(echo "\033[41m")
    fgred=$(echo "\033[31m")
#
    echo $SCRIPT_VERSION
#
    printf "\n${menu}**************************************************************${normal}\n"
    printf "\n${menu}*                     TERRAFORM Menu                    ${normal}\n"
    printf "\n${menu}**************************************************************${normal}\n"
    printf "${menu}**${number} 1)${menu} Install ROSA cluster with Terraform ${normal}\n"
    printf "${menu}**${number} 2)${menu} Delete ROSA cluster with Terraform ${normal}\n"
    printf "\n${menu}**************************************************************${normal}\n"
#
    echo "Current VPCs: " $CURRENT_VPC
    echo "Current ROSA clusters: " $CURRENT_HCP
#
    printf "\n${menu}**************************************************************${normal}\n"
    ui_read_menu_choice sub_tools $'\n'"Please enter a menu option (one key) or ${fgred}x${normal} to exit: "

while [[ "$sub_tools" != '' ]]
    do
 if [[ "$sub_tools" = '' ]]; then
      Errore;
    else
      case "$sub_tools" in
        1) clear;
#	    BLOCK_INST;
            option_picked "Option 1 Picked - Install a Terraform ROSA cluster - Public (Multi-AZ)";
            CHECK_BILLING_ACC
            HCP_Public_Terraform;
            sub_menu_terraform;
        ;;
        2) clear;
#	    BLOCK_INST;
            option_picked "Option 2 Picked - Delete a Terraform ROSA cluster";
            Delete_HCP_Public_Terraform
            sub_menu_terraform;
        ;;
        x)Fine;
        ;;
        \n)exit;
        ;;
        *)clear;
            ui_menu_invalid_choice;
            sub_menu_terraform;
        ;;
      esac
    fi
done
}
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
# SubMenu CLIs
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
sub_menu_CLIs(){
clear
export sub_tools="x"
    normal=$(echo "\033[m")
    menu=$(echo "\033[36m") #Blue
    number=$(echo "\033[33m") #yellow
    bgred=$(echo "\033[41m")
    fgred=$(echo "\033[31m")
#
    echo $SCRIPT_VERSION
#
    printf "\n${menu}**************************************************************${normal}\n"
    printf "\n${menu}*               Install / Update CLIs Menu                    *${normal}\n"
    printf "\n${menu}**************************************************************${normal}\n"
    printf "${menu}**${number} 1)${menu} Inst./Upd. AWS CLI 	       	 	   ${normal}\n"
    printf "${menu}**${number} 2)${menu} Inst./Upd. ROSA CLI 			   ${normal}\n"
    printf "${menu}**${number} 3)${menu} Inst./Upd. OC CLI		           ${normal}\n"
    printf "${menu}**${number} 4)${menu} Inst./Upd. Terraform CLI                  ${normal}\n"
    printf "${menu}**${number} 5)${menu} Inst./Upd. all CLIs (ROSA+OC+AWS+JQ)      ${normal}\n"
    printf "\n${menu}**************************************************************${normal}\n"
#
    echo "Current VPCs: " $CURRENT_VPC
    echo "Current ROSA clusters: " $CURRENT_HCP
#
    printf "\n${menu}**************************************************************${normal}\n"
    ui_read_menu_choice sub_tools $'\n'"Please enter a menu option (one key) or ${fgred}x${normal} to exit: "

while [[ "$sub_tools" != '' ]]
    do
 if [[ "$sub_tools" = '' ]]; then
      Errore;
    else
      case "$sub_tools" in
        1) clear;
            option_picked "Option 1 Picked - Install/Update AWS CLI ";
            set +e
            ( set -e; AWS_CLI )
            set -e;
            sub_menu_tools;
        ;;
        2) clear;
            option_picked "Option 2 Picked - Install/Update ROSA CLI";
            set +e
            ( set -e; ROSA_CLI )
            set -e;
            Countdown
            sub_menu_tools;
        ;;
        3) clear;
            option_picked "Option 3 Picked - Install/Update OC CLI";
            OC_CLI;
            sub_menu_tools;
        ;;
        4) clear;
            option_picked "Option 4 Picked - Install/Updat Terraform CLI";
            FORCE_INST_TERRAFORM_CLI;
            sub_menu_tools;
        ;;
        5) clear;
            option_picked "Option 5 Picked - Install/Updat all CLIs (plus some additional check)";
            INSTALL_ALL_CLIs;
            sub_menu_tools;
        ;;
        x)Fine;
        ;;
        \n)exit;
        ;;
        *)clear;
            ui_menu_invalid_choice;
            sub_menu_tools;
        ;;
      esac
    fi
done
}
# Bastion / automation entry points for SNO (single script, copied to EC2 bastion)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]] && [[ $# -gt 0 ]]; then
  case "$1" in
    sno-bastion-install-tools) sno_bastion_install_tools; exit $? ;;
    sno-bastion-create-cluster) sno_bastion_create_cluster; exit $? ;;
    sno-bastion-public-ingress) sno_bastion_ensure_public_ingress "${2:-}"; exit $? ;;
    sno-bastion-add-cluster) sno_bastion_add_cluster; exit $? ;;
    selftest-ui) rosa_hcp_selftest_ui; exit $? ;;
    sno-deploy)
      SNO_UNATTENDED=yes
      export SNO_UNATTENDED
      sno_unattended_full_deploy
      exit $?
      ;;
    sno-wait-ready)
      sno_wait_clusters_ready "${2:-5400}"
      exit $?
      ;;
    sno-clear-failed)
      sno_clear_failed "${@:2}"
      exit $?
      ;;
    sno-sync-credentials)
      sno_sync_credentials_from_bastion
      exit $?
      ;;
    sno-deploy-one)
      cd "$SNO_DIR" || exit 1
      _one="${2:-}"
      [[ -n "$_one" ]] || { echo "Usage: $0 sno-deploy-one <cluster-name>" >&2; exit 2; }
      sno_require_env || exit 1
      sno_require_bastion_key || exit 1
      _keep_batch=$(sno_inferred_batch_count)
      _keep_ready=$(grep "^SNO_READY_CLUSTERS=" "${SNO_DIR}/sno.env" 2>/dev/null | tail -1 | cut -d= -f2- || true)
      if [[ -f "${SNO_DIR}/sno.env.${_one}" ]]; then
        cp "${SNO_DIR}/sno.env" "${SNO_DIR}/sno.env._redeploy_bak"
        cp "${SNO_DIR}/sno.env.${_one}" "${SNO_DIR}/sno.env"
        # Ripristina bastion / batch / ready dal backup (il file slot è solo rete+subnet)
        grep -E '^(BASTION_|SNO_READY_|SNO_READY_CLUSTERS|SNO_DEPLOY_COUNT|SNO_BASTION_|SNO_DEPLOY_PARALLEL)' \
          "${SNO_DIR}/sno.env._redeploy_bak" 2>/dev/null | while IFS= read -r _ln; do
          [[ -n "$_ln" ]] || continue
          sno_env_set_key "${_ln%%=*}" "${_ln#*=}"
        done
        rm -f "${SNO_DIR}/sno.env._redeploy_bak"
      fi
      export SNO_FORCE_REDEPLOY=yes
      export SNO_DEPLOY_PARALLEL=no
      export SNO_DEPLOY_COUNT="${_keep_batch:-2}"
      sno_safe_source_sno_env
      sno_env_set_key CLUSTER_NAME "$_one"
      sno_env_set_key SNO_DEPLOY_PARALLEL no
      sno_env_set_key SNO_DEPLOY_COUNT "${_keep_batch:-2}"
      [[ -n "$_keep_ready" ]] && sno_env_set_key SNO_READY_CLUSTERS "$_keep_ready"
      sno_ensure_bastion_ready || exit 1
      stats_sno_install_attempt cli 1
      sno_log_step "Redeploy single SNO ${_one} (sequential, no parallel batch)"
      sno_deploy_one_cluster_via_bastion "$_one" || {
        stats_workflow_result "sno_install" fail "context=cli" "requested=1" "ok=0"
        trap - RETURN
        exit 1
      }
      sno_mark_cluster_ready "$_one" || {
        stats_workflow_result "sno_install" fail "context=cli" "requested=1" "ok=0"
        trap - RETURN
        exit 1
      }
      stats_sno_install_one_ok cli
      trap - RETURN
      option_picked_green "Cluster ${_one} ready — kubeconfig in ${SNO_DIR}/${_one}/auth"
      exit 0
      ;;
    sno-sync-bastion-tools)
      cd "$SNO_DIR" || exit 1
      sno_require_env || exit 1
      sno_require_bastion_key || exit 1
      sno_safe_source_sno_env
      export CLUSTER_OPENSHIFT_VERSION="${CLUSTER_OPENSHIFT_VERSION:-${OPENSHIFT_VERSION:-4.22.12}}"
      export OPENSHIFT_VERSION="${OPENSHIFT_VERSION:-$CLUSTER_OPENSHIFT_VERSION}"
      sno_persist_version_to_env
      sno_bastion_ensure_install_tools
      exit $?
      ;;
    stats-export-server)
      stats_export_server_bundle "${2:-}"
      exit $?
      ;;
    delete-all|delete-everything)
      various_checks || exit $?
      _da_yes=
      for _da_arg in "${@:2}"; do
        case "$_da_arg" in
          -y|--yes) _da_yes=yes ;;
        esac
      done
      if [[ "$_da_yes" != "yes" ]]; then
        printf "Delete EVERYTHING (irreversible)? [y/N] "
        read -r _da_yes_in </dev/tty || _da_yes_in=n
        [[ "${_da_yes_in:-}" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 0; }
      else
        DELETE_ALL_NONINTERACTIVE=yes
        export DELETE_ALL_NONINTERACTIVE
      fi
      stats_emit "delete_all" "phase=cli_start"
      _da_rc=0
      delete_everything_cascade || _da_rc=$?
      exit "$_da_rc"
      ;;
  esac
fi
#@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
show_menu
