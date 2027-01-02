# Input is the installer's normalized wgcf profile. Never print keys to logs.
BEGIN { FS = "=" }
/^[[:space:]]*Address[[:space:]]*=/ {
    if (++addresses != 1) exit 1
    split($2, parts, ",")
    ip = parts[1]
    gsub(/[[:space:]]/, "", ip)
    if (ip !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/) exit 1
    print "Address = " ip
    next
}
/^[[:space:]]*AllowedIPs[[:space:]]*=/ {
    if (++routes != 1 || $2 !~ /^[[:space:]]*0\.0\.0\.0\/0[[:space:]]*(,|$)/) exit 1
    print "AllowedIPs = 0.0.0.0/0"
    next
}
/^[[:space:]]*Endpoint[[:space:]]*=/ {
    if (++endpoints != 1 || $2 !~ /^[[:space:]]*[A-Za-z0-9.-]+:[0-9]+[[:space:]]*$/) exit 1
}
{ print }
END { if (addresses != 1 || routes != 1 || endpoints != 1) exit 1 }
