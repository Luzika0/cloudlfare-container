#!/usr/bin/env bash
# Import an authorized selective export into an existing running PN-CAM VPS.
# No restart, production DNS change, D1 query, or existing-row update.
set -Eeuo pipefail
umask 077
if [[ $# -ne 1 ]]; then
    echo "Usage: bash $0 /private/reseller-customers.json" >&2
    exit 2
fi

source_file=$(realpath "$1")
tool_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
vps_dir=/opt/pncam-vps/deploy/vps
[[ -s "$source_file" && -r "$tool_dir/import_reseller_export.py" && -r "$vps_dir/database.py" ]] || {
    echo "Missing source file, importer or installed VPS backup tool." >&2; exit 1;
}
cd "$vps_dir"
docker compose config --quiet
backup_dir=$(mktemp -d "$HOME/pncam-reseller-backup.XXXXXX")
echo "Backup directory: $backup_dir"
docker compose exec -T admin python - backup < database.py > "$backup_dir/before.sqlite"
[[ -s "$backup_dir/before.sqlite" ]] || { echo "Backup failed." >&2; exit 1; }

echo "Rehearsal on a disposable database copy"
cp "$backup_dir/before.sqlite" "$backup_dir/rehearsal.sqlite"
python3 "$tool_dir/import_reseller_export.py" "$source_file" "$backup_dir/rehearsal.sqlite" --apply
python3 "$tool_dir/import_reseller_export.py" "$source_file" "$backup_dir/rehearsal.sqlite"

# Send the export only over stdin, never in the process arguments or logs.
# The container's writable temporary directory is private and automatically removed.
bootstrap='import os, sys, tempfile, shutil
from pathlib import Path
os.umask(0o077)
with tempfile.TemporaryDirectory(prefix="pncam-import-") as root:
    source = Path(root) / "source.json"
    with source.open("wb") as f:
        shutil.copyfileobj(sys.stdin.buffer, f)
    code = sys.argv[1]
    sys.argv = ["import_reseller_export.py", str(source), "/data/pncam.sqlite3", "--apply"]
    exec(compile(code, "import_reseller_export.py", "exec"), {"__name__": "__main__"})'
echo "Applying only disabled accounts in a single transaction"
docker compose exec -T admin python -c "$bootstrap" "$(cat "$tool_dir/import_reseller_export.py")" < "$source_file"
echo "Import complete. Existing accounts were not modified. Review and activate imported accounts in the admin panel."
