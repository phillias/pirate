#!/bin/sh
# Source .env file and exec the main command
if [ -f /run/config-secrets/.env ]; then
    while IFS= read -r line; do
        case "$line" in
            ""|\#*) continue ;;
        esac
        key="${line%%=*}"
        val="${line#*=}"
        # Strip surrounding single quotes
        val="${val#\'}"
        val="${val%\'}"
        export "$key=$val"
    done < /run/config-secrets/.env
fi
exec flexget
