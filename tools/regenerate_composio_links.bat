@echo off
REM ============================================================
REM  regenerate_composio_links.bat
REM  Re-issue FRESH Composio connect links for every toolkit.
REM  Use when links are expired: "Link session not found or expired".
REM
REM  - Never prints or stores any secret value. COMPOSIO_API_KEY is read
REM    from the process env or HKCU User scope into memory only; it is NOT
REM    written to this script, echoed, or logged. Pure batch cannot read the
REM    Credential Manager entry 'ghost:composio' safely, so USER-SCOPE env
REM    is used. Do NOT paste the key on any command line.
REM  - Does NOT delete old EXPIRED/INITIATED connections (nothing removed).
REM  - Old links cannot be reused; a fresh session is created per toolkit.
REM  - You still have to APPROVE each printed redirect_url in your browser.
REM  - Restart your AI apps afterwards and verify: composio connections list.
REM
REM  Toolkit slugs verified live. NOTE: 'upstash_mcp' (not 'upstash').
REM  'cloudflare'  = paste-token page; paste your Cloudflare token yourself.
REM  'sentry'      = OAuth-only in Composio (SENTRY_ACCESS_TOKEN can't substitute).
REM  'github'      = if linking an ADDITIONAL account while one is active,
REM                  add --alias <name> (not needed when old is EXPIRED).
REM ============================================================

setlocal EnableDelayedExpansion

REM ---- list of toolkits to re-link (edit freely) ----
set "TOOLKITS=github gmail sentry vercel upstash_mcp cloudflare supabase notion stripe resend"

REM ---- locate the Composio CLI (no PATH needed; COMPOSIO_CLI overrides) ----
if not defined COMPOSIO_CLI set "COMPOSIO_CLI=%USERPROFILE%\.composio\composio.exe"
if exist "%COMPOSIO_CLI%" goto :cli_ready
for /f "delims=" %%P in ('where composio 2^>nul') do set "COMPOSIO_CLI=%%P"
:cli_ready
if not exist "%COMPOSIO_CLI%" goto :nocli

REM ---- obtain key WITHOUT printing it (process env, else HKCU User scope) ----
if defined COMPOSIO_API_KEY goto :key_ready
for /f "tokens=3" %%A in ('reg query "HKCU\Environment" /v COMPOSIO_API_KEY 2^>nul ^| findstr /I COMPOSIO_API_KEY') do set "COMPOSIO_API_KEY=%%A"
:key_ready
if not defined COMPOSIO_API_KEY goto :nokey

echo Regenerating fresh Composio links for:
echo   %TOOLKITS%
echo CLI: %COMPOSIO_CLI%
echo Approve each URL printed below in your browser. Nothing is deleted. No secret is shown.
echo.

for %%T in (%TOOLKITS%) do (
  echo ===============================
  echo  %%T
  echo ===============================
  "%COMPOSIO_CLI%" link %%T --no-wait --no-browser
  echo.
)

echo Done. Nothing was deleted. Restart your apps, approve links, then verify:
echo   "%COMPOSIO_CLI%" connections list
endlocal
exit /b 0

:nocli
echo [ERROR] composio.exe not found. Looked at: 1>&2
echo   %COMPOSIO_CLI% 1>&2
echo   PATH via 'where composio' 1>&2
echo Set COMPOSIO_CLI=full\path\to\composio.exe or run 'composio login'. 1>&2
endlocal
exit /b 1

:nokey
echo [ERROR] COMPOSIO_API_KEY not set in this shell or HKCU User scope. 1>&2
echo Set it in Windows Settings (user env vars) - not on a command line. Nothing was changed. 1>&2
endlocal
exit /b 1
