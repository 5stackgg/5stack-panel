#!/bin/bash

replace_rand32_in_env_files() {
    local secrets_dir=$1
    
    if [ ! -d "$secrets_dir" ]; then
        echo "Warning: Secrets directory $secrets_dir not found, skipping RAND32 replacement..."
        return
    fi
    
    # Replace each $(RAND32) with its OWN fresh random value. The previous global
    # (g) sed used one value per file, so paired secrets came out identical
    # (e.g. APP_KEY == ENC_SECRET, S3_ACCESS_KEY == S3_SECRET) and learning the
    # semi-public one leaked its partner. Rewrite line by line using bash's
    # replace-first substitution (not sed) so each occurrence gets a distinct
    # value and no secret is ever interpreted as a sed pattern.
    for env_file in "$secrets_dir"/*.env; do
        if [[ ! -f "$env_file" ]]; then
            continue
        fi
        chmod 600 "$env_file" || return 1
        if grep -qF '$(RAND32)' "$env_file"; then
            local tmp_file random_string
            tmp_file=$(mktemp) || return 1
            while IFS= read -r line || [[ -n "$line" ]]; do
                while [[ "$line" == *'$(RAND32)'* ]]; do
                    # base64 alphabet minus '/' and padding '='; the remaining
                    # chars ([A-Za-z0-9+_]) are all literal in the replacement.
                    if ! random_string=$(openssl rand -base64 32) || [ "${#random_string}" -lt 44 ]; then
                        rm -f "$tmp_file"
                        echo "Error: could not make a secret for $env_file; is openssl installed? Install it, then run this again." >&2
                        return 1
                    fi
                    random_string=${random_string//[\/=]/_}
                    line=${line/'$(RAND32)'/$random_string}
                done
                if ! printf '%s\n' "$line" >> "$tmp_file"; then
                    rm -f "$tmp_file"
                    echo "Error: could not write $env_file; is the disk full?" >&2
                    return 1
                fi
            done < "$env_file"
            mv "$tmp_file" "$env_file" || return 1
        fi
    done
}

