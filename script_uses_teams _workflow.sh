#!/bin/bash

# ================================
# Certificate Renewal Checker (AdaptiveCard for Teams - Sorted by Urgency)
# ================================

LOG_FILE="/var/log/cert_renew.log"
CERT_DIR="/etc/letsencrypt/live"
THRESHOLD_DAYS=20 #you can change this
TEAMS_WEBHOOK_URL="https://your-teams-workflow-webhook-url"

# Initialize counters
valid_count=0
renew_count=0
renew_success=0
renew_fail=0
critical_count=0

# Function to log with timestamp
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

# Collect cert list (only those with fullchain.pem)
certs=$(for d in $(ls -1 "$CERT_DIR"); do
    if [ -f "$CERT_DIR/$d/fullchain.pem" ]; then
        echo "$d"
    fi
done)

# AdaptiveCard body array
card_body=$(jq -n '[]')

log "===== Starting certificate check ====="

if [ -z "$certs" ]; then
    log "⚠️ No certificates found in $CERT_DIR"
    card_body=$(echo "$card_body" | jq \
        '. += [{
            "type": "TextBlock",
            "text": "⚠️ No certificates found in /etc/letsencrypt/live",
            "wrap": true,
            "color": "warning"
        }]')
else
    log "Certificates found in $CERT_DIR: $certs"

    # Add cert list block to Teams card
    certs_text=$(echo "$certs" | sed 's/^/- /')
    card_body=$(echo "$card_body" | jq \
        --arg ct "🔎 Certificates found in $CERT_DIR:\n$certs_text" \
        '. += [{"type":"TextBlock","text":$ct,"wrap":true,"separator":true}]')

    # Add header row for the table
    card_body=$(echo "$card_body" | jq \
        '. += [{
            "type": "ColumnSet",
            "columns": [
                {"type": "Column","width": 2,"items":[{"type":"TextBlock","text":"🌐 Domain","weight":"Bolder"}]},
                {"type": "Column","width": 2,"items":[{"type":"TextBlock","text":"📅 Expiry","weight":"Bolder"}]},
                {"type": "Column","width": 2,"items":[{"type":"TextBlock","text":"🛠 Status","weight":"Bolder"}]}
            ]
        }]')

    # Temp file to store rows with urgency level
    tmpfile=$(mktemp)

    # Loop through certificates
    for domain in $certs; do
        cert_file="$CERT_DIR/$domain/fullchain.pem"

        expiry_date=$(openssl x509 -enddate -noout -in "$cert_file" | cut -d= -f2)
        expiry_epoch=$(date -d "$expiry_date" +%s)
        now_epoch=$(date +%s)
        days_left=$(( (expiry_epoch - now_epoch) / 86400 ))

        log "Checking $domain → Expiry: $expiry_date ($days_left days left)"

        urgency=4  # default = valid
        status=""
        status_color="good"
        expiry_display="$expiry_date ($days_left days left)"

        if [ "$days_left" -le "$THRESHOLD_DAYS" ]; then
            log "🔄 $domain → Renewal needed ($days_left days left)"
            renew_count=$((renew_count+1))
            urgency=2

            if certbot renew --cert-name "$domain" --dns-cloudflare \
                --dns-cloudflare-credentials ~/etc/letsencrypt/cloudflare.ini \
                --dns-cloudflare-propagation-seconds 20 \
                --preferred-challenges dns-01; then

                log "⏳ Waiting 10s before re-check..."
                sleep 10
                if [ -f "$cert_file" ]; then
                    new_expiry=$(openssl x509 -enddate -noout -in "$cert_file" | cut -d= -f2)
                    log "✅ $domain → Renewal successful, new expiry: $new_expiry"
                    renew_success=$((renew_success+1))
                    status="🟢 Renewal successful"
                    status_color="good"
                    expiry_display="$new_expiry"
                    urgency=4
                else
                    log "❌ $domain → Renewal failed"
                    renew_fail=$((renew_fail+1))
                    status="❌ Renewal failed (check logs)"
                    status_color="attention"
                    urgency=1
                fi
            else
                log "❌ $domain → Renewal failed (certbot error)"
                renew_fail=$((renew_fail+1))
                status="❌ Renewal failed (check logs)"
                status_color="attention"
                urgency=1
            fi
        else
            valid_count=$((valid_count+1))
            if [ "$days_left" -le 7 ]; then
                log "❌ $domain → CRITICAL: expires in $days_left days!"
                critical_count=$((critical_count+1))
                status="❌ Critical: expires soon"
                status_color="attention"
                urgency=0
            elif [ "$days_left" -le 30 ]; then
                log "⚠️ $domain → Expiring soon ($days_left days left)"
                status="⚠️ Expiring soon"
                status_color="warning"
                urgency=3
            else
                log "✅ $domain → Still valid ($days_left days left)"
                status="✅ Still valid"
                status_color="good"
                urgency=4
            fi
        fi

        # Store row in temp file with urgency
        echo "$urgency|$domain|$expiry_display|$status|$status_color" >> "$tmpfile"
    done

    # Sort rows by urgency (0=critical → 4=valid)
    while IFS="|" read -r urgency domain expiry_display status status_color; do
        card_body=$(echo "$card_body" | jq \
            --arg d "$domain" \
            --arg e "$expiry_display" \
            --arg s "$status" \
            --arg c "$status_color" \
            '. += [{
                "type": "ColumnSet",
                "columns": [
                    {"type":"Column","width":2,"items":[{"type":"TextBlock","text":$d,"wrap":true}]},
                    {"type":"Column","width":2,"items":[{"type":"TextBlock","text":$e,"wrap":true}]},
                    {"type":"Column","width":2,"items":[{"type":"TextBlock","text":$s,"wrap":true,"color":$c}]}
                ]
            }]')
    done < <(sort -n "$tmpfile")

    rm -f "$tmpfile"
fi

# Add summary row
summary="✅ Valid: $valid_count | 🔄 Renewal Needed: $renew_count | 🟢 Renewal Successful: $renew_success | ❌ Renewal Failed: $renew_fail | 🚨 Critical: $critical_count"
card_body=$(echo "$card_body" | jq \
    --arg s "$summary" \
    '. += [{"type":"TextBlock","text":$s,"wrap":true,"separator":true}]')

# Build AdaptiveCard
adaptive_card=$(jq -n \
    --argjson body "$card_body" \
    '{
        type: "message",
        attachments: [
            {
                contentType: "application/vnd.microsoft.card.adaptive",
                content: {
                    "$schema": "http://adaptivecards.io/schemas/adaptive-card.json",
                    "type": "AdaptiveCard",
                    "version": "1.4",
                    "body": $body
                }
            }
        ]
    }')

# Send to Teams (with retry once if failed)
if curl -s -H "Content-Type: application/json" \
     -d "$adaptive_card" \
     "$TEAMS_WEBHOOK_URL"; then
    log "📨 Teams notification sent successfully"
else
    log "⚠️ Teams notification failed, retrying in 5s..."
    sleep 5
    if curl -s -H "Content-Type: application/json" \
         -d "$adaptive_card" \
         "$TEAMS_WEBHOOK_URL"; then
        log "📨 Teams notification sent successfully on retry"
    else
        log "❌ Teams notification failed after retry"
    fi
fi

log "===== Certificate check completed ====="
