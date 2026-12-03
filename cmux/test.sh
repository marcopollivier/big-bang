#!/usr/bin/env bash
# Testes do cmux/bin/ai-usage com curl/security/sqlite3/cmux FALSOS (nada de
# rede nem de credencial real). Confere o JSON normalizado, os erros visíveis, o
# que é publicado no cmux e que NENHUM token vaza em argv/saída.
# Uso: cmux/test.sh   (roda também no CI)
# Os valores esperados têm "$" literal (US$), entre aspas simples de propósito:
# shellcheck disable=SC2016
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
bin="$here/bin/ai-usage"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0 fail=0

ok() { pass=$((pass + 1)); }
bad() {
  fail=$((fail + 1))
  printf 'FAIL %s\n' "$1"
  [[ -n "${2:-}" ]] && printf '%s\n' "$2" | sed 's/^/       /'
}
# eq DESCRIÇÃO OBTIDO ESPERADO
eq() { if [[ "$2" == "$3" ]]; then ok; else bad "$1" "esperado: $3"$'\n'"veio:     $2"; fi; }
# has DESCRIÇÃO TEXTO TRECHO
has() { if [[ "$2" == *"$3"* ]]; then ok; else bad "$1" "faltou: $3"$'\n'"em: $2"; fi; }
hasnt() { if [[ "$2" != *"$3"* ]]; then ok; else bad "$1" "não devia ter: $3"; fi; }

# --- fakes ------------------------------------------------------------------------
fb="$tmp/fakebin"
mkdir -p "$fb"
cat >"$fb/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE/curl-argv.log"
cat >>"$FAKE/curl-stdin.log"
out="" url=""
while (($#)); do
  case "$1" in
  -o) out="$2"; shift 2 ;;
  -w | -H | -A | -K | --max-time) shift 2 ;;
  -*) shift ;;
  *) url="$1"; shift ;;
  esac
done
case "$url" in *anthropic.com*) p=claude ;; *cursor.com*) p=cursor ;; *) p=x ;; esac
if [[ ! -f "$FAKE/$p.code" ]]; then printf '000'; exit 7; fi
cp "$FAKE/$p.body" "$out" 2>/dev/null || : >"$out"
printf '%s' "$(cat "$FAKE/$p.code")"
EOF
cat >"$fb/security" <<'EOF'
#!/usr/bin/env bash
[[ -f "$FAKE/keychain" ]] || exit 44
cat "$FAKE/keychain"
EOF
cat >"$fb/sqlite3" <<'EOF'
#!/usr/bin/env bash
[[ -f "$FAKE/cursor.token" ]] && cat "$FAKE/cursor.token"
exit 0
EOF
cat >"$fb/cmux" <<'EOF'
#!/usr/bin/env bash
(IFS='|'; printf '%s\n' "$*") >>"$FAKE/cmux.log"
case "$1" in
list-workspaces) cat "$FAKE/workspaces.json" 2>/dev/null || echo '{"workspaces":[]}' ;;
new-workspace) echo "OK workspace:9" ;;
esac
exit 0
EOF
chmod +x "$fb"/*

b64url() { printf '%s' "$1" | base64 | tr -d '=\n' | tr '/+' '_-'; }
jwt() { echo "$(b64url '{"alg":"HS256"}').$(b64url "$1").c2ln"; }
now="$(date +%s)"
cursor_jwt="$(jwt "{\"sub\":\"auth0|user_123\",\"exp\":$((now + 86400))}")"
claude_tok="token-falso-claude-SEGREDO"

# reset: estado padrão "tudo certo"; os casos mexem só no que precisam.
reset() {
  export FAKE="$tmp/case$((pass + fail))"
  rm -rf "$FAKE"
  mkdir -p "$FAKE"
  : >"$FAKE/state.vscdb"
  jq -nc --arg t "$claude_tok" --argjson e "$(((now + 3600) * 1000))" \
    '{claudeAiOauth:{accessToken:$t, refreshToken:"rt-SEGREDO", expiresAt:$e, scopes:["user:profile"]}}' >"$FAKE/keychain"
  echo 200 >"$FAKE/claude.code"
  cat >"$FAKE/claude.body" <<'EOF'
{"five_hour":{"utilization":42.6,"resets_at":"2026-12-03T18:00:00.123456+00:00"},
 "seven_day":{"utilization":18,"resets_at":"2026-12-08T09:00:00+00:00"},
 "seven_day_opus":null,
 "extra_usage":{"is_enabled":true,"monthly_limit":30000,"used_credits":21234,"utilization":70.78}}
EOF
  printf '%s' "$cursor_jwt" >"$FAKE/cursor.token"
  echo 200 >"$FAKE/cursor.code"
  cat >"$FAKE/cursor.body" <<'EOF'
{"billingCycleStart":"2026-11-05T00:00:00.000Z","billingCycleEnd":"2026-12-05T00:00:00.000Z",
 "membershipType":"enterprise","limitType":"user","isUnlimited":false,
 "individualUsage":{"plan":{"enabled":true,"used":2000,"limit":2000,"remaining":0},
                    "onDemand":{"enabled":true,"used":1800,"limit":8000,"remaining":6200},
                    "overall":{"enabled":true,"used":3800,"limit":10000,"remaining":6200}},
 "teamUsage":{"pooled":{"enabled":false}}}
EOF
}
run() { # roda o ai-usage com os fakes; stdout → $out, exit → $rc
  out="$(PATH="$fb:$PATH" HOME="$FAKE/home" AI_USAGE_CACHE="$FAKE/cache.json" \
    AI_USAGE_CURSOR_DB="$FAKE/state.vscdb" AI_USAGE_CLAUDE_CREDS="$FAKE/creds.json" \
    CMUX_WORKSPACE_ID="${WS-ws-1}" "$bin" "$@" 2>"$FAKE/stderr")"
  rc=$?
}

# --- fetch: caminho feliz ------------------------------------------------------------
reset
run fetch
eq "fetch exit 0" "$rc" 0
eq "claude 5h" "$(jq -c '.claude.five_hour.pct' <<<"$out")" 42
eq "claude 5h reset" "$(jq -c '.claude.five_hour.resets_at' <<<"$out")" "$(jq -n '"2026-12-03T18:00:00Z" | fromdateiso8601')"
eq "claude 7d" "$(jq -c '.claude.seven_day.pct' <<<"$out")" 18
eq "claude mês (centavos → US$)" "$(jq -c '.claude.month' <<<"$out")" '{"used":212.34,"limit":300,"pct":70}'
eq "cursor usa o teto pessoal (overall)" "$(jq -c '.cursor | [.kind,.used,.limit,.pct]' <<<"$out")" '["overall",38,100,38]'
eq "cursor fim do ciclo" "$(jq -c '.cursor.cycle_end' <<<"$out")" "$(jq -n '"2026-12-05T00:00:00Z" | fromdateiso8601')"
eq "cursor on-demand" "$(jq -c '.cursor.on_demand' <<<"$out")" '{"used":18,"limit":80}'
eq "cache = saída" "$(cat "$FAKE/cache.json")" "$out"
# Segurança: token só no stdin do curl, nunca em argv, saída ou cache.
argv="$(cat "$FAKE/curl-argv.log")"
stdin_log="$(cat "$FAKE/curl-stdin.log")"
hasnt "token do Claude fora do argv" "$argv" "$claude_tok"
hasnt "token do Cursor fora do argv" "$argv" "$cursor_jwt"
has "Claude: Bearer pelo stdin" "$stdin_log" "Authorization: Bearer $claude_tok"
has "Claude: header beta" "$stdin_log" "anthropic-beta: oauth-2025-04-20"
has "Cursor: cookie com user id + token" "$stdin_log" "WorkosCursorSessionToken=user_123%3A%3A$cursor_jwt"
hasnt "token fora da saída/cache" "$out" "SEGREDO"

# --- Claude: falhas ---------------------------------------------------------------------
reset
echo 401 >"$FAKE/claude.code"
run fetch
eq "claude 401 → ok:false" "$(jq -c '.claude.ok' <<<"$out")" false
has "claude 401 → pede login" "$(jq -r '.claude.error' <<<"$out")" "401"
eq "claude 401 não derruba o cursor" "$(jq -c '.cursor.ok' <<<"$out")" true

reset
echo 429 >"$FAKE/claude.code"
run fetch
has "claude 429 → explica" "$(jq -r '.claude.error' <<<"$out")" "limite de consultas"

reset
rm "$FAKE/claude.code"
run fetch
has "claude sem rede" "$(jq -r '.claude.error' <<<"$out")" "sem rede"

reset
jq -c '.claudeAiOauth.expiresAt = 1000' "$FAKE/keychain" >"$FAKE/k" && mv "$FAKE/k" "$FAKE/keychain"
run fetch
has "claude token vencido" "$(jq -r '.claude.error' <<<"$out")" "vencido"
hasnt "token vencido: nem chama a API" "$(cat "$FAKE/curl-argv.log")" "anthropic"

reset
mv "$FAKE/keychain" "$FAKE/creds.json"
run fetch
eq "claude: fallback para ~/.claude/.credentials.json" "$(jq -c '.claude.ok' <<<"$out")" true

reset
rm "$FAKE/keychain"
run fetch
has "claude sem login" "$(jq -r '.claude.error' <<<"$out")" "sem login"

reset
echo '{"five_hour":null,"seven_day":{"utilization":5},"extra_usage":{"is_enabled":false}}' >"$FAKE/claude.body"
run fetch
eq "claude: campos ausentes viram null" "$(jq -c '.claude | [.ok,.five_hour,.seven_day.pct,.month]' <<<"$out")" '[true,null,5,null]'

reset
echo '<html>oops</html>' >"$FAKE/claude.body"
run fetch
has "claude: resposta não-JSON" "$(jq -r '.claude.error' <<<"$out")" "formato inesperado"

# --- Cursor: falhas e variações ---------------------------------------------------------
reset
printf 'cursor-safe-storage:v1:abc' >"$FAKE/cursor.token"
run fetch
has "cursor criptografado" "$(jq -r '.cursor.error' <<<"$out")" "criptografado"

reset
jwt "{\"sub\":\"auth0|user_123\",\"exp\":$((now - 10))}" >"$FAKE/cursor.token"
run fetch
has "cursor vencido" "$(jq -r '.cursor.error' <<<"$out")" "vencido"

reset
rm "$FAKE/cursor.token"
run fetch
has "cursor sem login" "$(jq -r '.cursor.error' <<<"$out")" "sem login"

reset
jq -c 'del(.individualUsage.overall)' "$FAKE/cursor.body" >"$FAKE/c" && mv "$FAKE/c" "$FAKE/cursor.body"
run fetch
eq "cursor sem overall → plano" "$(jq -c '.cursor | [.kind,.used,.limit]' <<<"$out")" '["plan",20,20]'

reset
jq -c '.individualUsage.overall.enabled = false' "$FAKE/cursor.body" >"$FAKE/c" && mv "$FAKE/c" "$FAKE/cursor.body"
run fetch
eq "cursor overall desligado → plano" "$(jq -c '.cursor.kind' <<<"$out")" '"plan"'

reset
echo '{"individualUsage":{},"teamUsage":{}}' >"$FAKE/cursor.body"
run fetch
has "cursor sem limite numérico" "$(jq -r '.cursor.error' <<<"$out")" "sem limite"

reset
echo 403 >"$FAKE/cursor.code"
run fetch
has "cursor 403" "$(jq -r '.cursor.error' <<<"$out")" "403"

# --- publish ------------------------------------------------------------------------------
reset
run publish
log="$(cat "$FAKE/cmux.log")"
eq "publish exit 0" "$rc" 0
has "pill 5h verde" "$log" "set-status|ai-claude-5h|Claude 5h 42%|--icon|sparkle|--color|#34C759|--priority|40"
has "pill 7d" "$log" "set-status|ai-claude-7d|7d 18%|"
has "pill mês laranja (70%), US$ arredondado" "$log" 'set-status|ai-claude-month|mês $212/$300|--icon|dollarsign.circle|--color|#FF9500'
has "pill cursor" "$log" 'set-status|ai-cursor|Cursor $38/$100|--icon|cursorarrow|--color|#34C759'
has "progresso = maior uso" "$log" "set-progress|0.70|--label|maior uso: 70%"
has "descrição do workspace" "$log" "workspace-action|--action|set-description|--description|Claude 5h 42%"
has "descrição: linha do Claude" "$out" "Claude 5h 42% (reseta"
has "descrição: linha do Cursor" "$out" "Cursor \$38/\$100 (38%, até"

reset
echo 401 >"$FAKE/claude.code"
rm "$FAKE/cursor.token"
run publish
log="$(cat "$FAKE/cmux.log")"
has "falha → pill cinza do Claude" "$log" "set-status|ai-claude-5h|Claude ?|--icon|sparkle|--color|#8E8E93"
has "falha → pill cinza do Cursor" "$log" "set-status|ai-cursor|Cursor ?|--icon|cursorarrow|--color|#8E8E93"
hasnt "falha → sem pill de 7d" "$log" "ai-claude-7d"
hasnt "falha → sem barra de progresso" "$log" "set-progress"
has "falha → erro na descrição" "$out" "Claude: Claude HTTP 401"

reset
WS="" run publish
eq "publish fora do cmux → exit 1" "$rc" 1

# --- start / watch / probe ---------------------------------------------------------------
reset
run start
has "start cria o workspace sem foco" "$(cat "$FAKE/cmux.log")" "new-workspace|--name|📊 IA|--command|ai-usage watch|--focus|false"

reset
echo '{"workspaces":[{"id":"a","ref":"workspace:1","title":"📊 IA"}]}' >"$FAKE/workspaces.json"
run start
hasnt "start não duplica" "$(cat "$FAKE/cmux.log")" "new-workspace"
has "start avisa que já existe" "$out" "já está aberto"

reset
run watch -i 10
eq "watch: intervalo mínimo" "$rc" 1

# watch: publica, não sobe um 2º loop e, no Ctrl+C (TERM), limpa as pills.
reset
mkdir -p "$FAKE/home"
(PATH="$fb:$PATH" HOME="$FAKE/home" TERM=dumb AI_USAGE_CACHE="$FAKE/cache.json" AI_USAGE_INTERVAL=60 \
  AI_USAGE_CURSOR_DB="$FAKE/state.vscdb" CMUX_WORKSPACE_ID=ws-1 "$bin" watch >/dev/null 2>&1) &
wpid=$!
for _ in $(seq 50); do grep -q 'set-progress' "$FAKE/cmux.log" 2>/dev/null && break; sleep 0.1; done
has "watch fixa o workspace" "$(cat "$FAKE/cmux.log")" "workspace-action|--action|pin"
has "watch publica" "$(cat "$FAKE/cmux.log")" "set-status|ai-claude-5h|Claude 5h 42%"
run watch
eq "watch: não sobe um 2º loop" "$rc" 1
has "watch: avisa do loop existente" "$(cat "$FAKE/stderr")" "já há um watch rodando"
pkill -TERM -P "$wpid" 2>/dev/null
kill -TERM "$wpid" 2>/dev/null
wait "$wpid" 2>/dev/null
for _ in $(seq 30); do grep -q 'clear-progress' "$FAKE/cmux.log" && break; sleep 0.1; done
has "watch: Ctrl+C limpa as pills" "$(cat "$FAKE/cmux.log")" "clear-status|ai-cursor"
eq "watch: pidfile removido" "$(ls "$FAKE"/cache.watch.pid 2>/dev/null)" ""

reset
run probe
hasnt "probe não mostra o token do Claude" "$out" "$claude_tok"
hasnt "probe não mostra o token do Cursor" "$out" "$cursor_jwt"
hasnt "probe não mostra o refresh token" "$out" "rt-SEGREDO"
has "probe mostra a estrutura da resposta" "$out" '"utilization"'

echo "cmux/test.sh: $pass ok, $fail falha(s)"
((fail == 0))
