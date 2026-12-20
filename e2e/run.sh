#!/usr/bin/env bash
# End-to-end test: runs the real mysql-chunker binary against a MySQL server
# with a few hundred thousand rows and checks that chunking gives exactly the
# same result as running the statement once, without chunks.
#
# For each scenario the table foo gets the chunked statement and foo_expected
# gets the same change in one statement. Both must end with the same rows and
# the tool must report the same number of rows affected.
#
# Environment: MYSQL_HOST (127.0.0.1), MYSQL_PORT (3306), MYSQL_USER (root),
# MYSQL_PWD, ROWS (500000), BIN (./mysql-chunker).

set -euo pipefail

MYSQL_HOST=${MYSQL_HOST:-127.0.0.1}
MYSQL_PORT=${MYSQL_PORT:-3306}
MYSQL_USER=${MYSQL_USER:-root}
export MYSQL_PWD=${MYSQL_PWD:-}
ROWS=${ROWS:-500000}
BIN=${BIN:-./mysql-chunker}
SCHEMA=mysql_chunker_e2e

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

FAILED=0

sql() {
	mysql --protocol=TCP -h "$MYSQL_HOST" -P "$MYSQL_PORT" -u "$MYSQL_USER" -N -B "$SCHEMA" -e "$1"
}

chunker() {
	"$BIN" --host="$MYSQL_HOST" --port="$MYSQL_PORT" --user="$MYSQL_USER" \
		--schema="$SCHEMA" --table=foo --key=id --sleep=0 "$@"
}

# checksum prints the row count and a checksum of the columns the tests own.
# modified_at is left out: MySQL sets it on every update.
checksum() {
	sql "SELECT COUNT(*), COALESCE(BIT_XOR(CRC32(CONCAT_WS('#', id, bar_id, value, status, created_at))), 0) FROM $1"
}

# rows_affected prints N from the "Total rows affected: N" summary line.
rows_affected() {
	sed -n 's/.*Total rows affected: \([0-9]*\).*/\1/p' "$1" | tail -1
}

reset_tables() {
	sql "DROP TABLE IF EXISTS foo, foo_expected;
		CREATE TABLE foo LIKE foo_seed; INSERT INTO foo SELECT * FROM foo_seed;
		CREATE TABLE foo_expected LIKE foo_seed; INSERT INTO foo_expected SELECT * FROM foo_seed;"
}

pass() { echo "PASS  $1"; }
fail() {
	echo "FAIL  $1: $2"
	FAILED=1
}

# check NAME GOT WANT passes when GOT equals WANT.
check() {
	if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1" "got $2, expected $3"; fi
}

# compare NAME EXPECTED_ROWS OUTPUT_FILE checks rows affected and final state.
compare() {
	local name=$1 expected=$2 out=$3 got want have
	got=$(rows_affected "$out")
	want=$(checksum foo_expected)
	have=$(checksum foo)
	if [[ "$got" != "$expected" ]]; then
		fail "$name" "rows affected $got, expected $expected"
		cat "$out"
	elif [[ "$have" != "$want" ]]; then
		fail "$name" "table differs: got [$have], expected [$want]"
	else
		pass "$name ($got rows)"
	fi
}

# scenario NAME TEMPLATE REFERENCE_SQL [FLAGS...] runs TEMPLATE with the tool
# on foo and REFERENCE_SQL once on foo_expected, then compares them.
scenario() {
	local name=$1 template=$2 reference=$3 expected
	shift 3
	reset_tables
	echo "$template" > "$WORK/template.sql"
	expected=$(sql "$reference; SELECT ROW_COUNT();")
	local code=0
	chunker --template="$WORK/template.sql" "$@" > "$WORK/out.log" 2>&1 || code=$?
	if [[ $code -ne 0 ]]; then
		fail "$name" "exit code $code"
		cat "$WORK/out.log"
		return
	fi
	compare "$name" "$expected" "$WORK/out.log"
}

echo "== Seed $ROWS rows"
mysql --protocol=TCP -h "$MYSQL_HOST" -P "$MYSQL_PORT" -u "$MYSQL_USER" -e "DROP DATABASE IF EXISTS $SCHEMA; CREATE DATABASE $SCHEMA"
# Deterministic data with holes in the ids (every 7th id is missing), like a
# table after deletes.
sql "CREATE TABLE foo_seed (
		id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
		bar_id BIGINT UNSIGNED NOT NULL,
		value VARCHAR(32) NOT NULL,
		status SMALLINT NOT NULL DEFAULT 0,
		created_at TIMESTAMP NULL DEFAULT NULL,
		modified_at TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
		PRIMARY KEY (id),
		KEY bar_idx (bar_id),
		KEY status_idx (status)
	) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
	SET SESSION cte_max_recursion_depth = $ROWS;
	INSERT INTO foo_seed (id, bar_id, value, status, created_at)
	WITH RECURSIVE s(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM s WHERE n < $ROWS)
	SELECT n, (n * 7919) % 1000003, MD5(n), n % 5, TIMESTAMP '2026-01-01 00:00:00' + INTERVAL n % 30 DAY
	FROM s WHERE n % 7 <> 0;
	CREATE TABLE nothing LIKE foo_seed;"
echo "$(sql 'SELECT COUNT(*) FROM foo_seed') rows, max id $(sql 'SELECT MAX(id) FROM foo_seed')"

echo "== Scenarios"

scenario "range update, chunk 10000" \
	"UPDATE [TABLE] SET status = 9 WHERE id BETWEEN [START] AND [END] AND status = 1" \
	"UPDATE foo_expected SET status = 9 WHERE status = 1" \
	--chunk=10000

scenario "range update, odd chunk 7777" \
	"UPDATE [TABLE] SET status = 9 WHERE id BETWEEN [START] AND [END] AND status = 1" \
	"UPDATE foo_expected SET status = 9 WHERE status = 1" \
	--chunk=7777

scenario "range update, chunk bigger than the table" \
	"UPDATE [TABLE] SET status = 9 WHERE id BETWEEN [START] AND [END] AND status = 1" \
	"UPDATE foo_expected SET status = 9 WHERE status = 1" \
	--chunk=$((ROWS * 2))

scenario "range update with --start and --end" \
	"UPDATE [TABLE] SET status = 9 WHERE id BETWEEN [START] AND [END] AND status = 1" \
	"UPDATE foo_expected SET status = 9 WHERE status = 1 AND id BETWEEN 12345 AND 345678" \
	--chunk=10000 --start=12345 --end=345678

scenario "range delete" \
	"DELETE FROM [TABLE] WHERE id BETWEEN [START] AND [END] AND status = 3" \
	"DELETE FROM foo_expected WHERE status = 3" \
	--chunk=5000

# A SELECT with the same WHERE counts the rows an UPDATE would change.
reset_tables
echo "SELECT id FROM [TABLE] WHERE id BETWEEN [START] AND [END] AND status = 1" > "$WORK/template.sql"
chunker --template="$WORK/template.sql" --chunk=10000 > "$WORK/out.log" 2>&1
want=$(sql "SELECT COUNT(*) FROM foo_seed WHERE status = 1")
got=$(rows_affected "$WORK/out.log")
check "select counts the rows to change ($want)" "$got" "$want"

# File of IDs as written by mysql without -N: the header line is ignored.
{
	echo id
	sql "SELECT id FROM foo_seed WHERE bar_id % 11 = 0 ORDER BY id"
} > "$WORK/ids.txt"
scenario "file ids update" \
	"UPDATE [TABLE] SET status = 8 WHERE id IN ([FILE_IDS])" \
	"UPDATE foo_expected SET status = 8 WHERE bar_id % 11 = 0" \
	--chunk=1000 --fileids="$WORK/ids.txt"

# Dry run changes nothing.
reset_tables
echo "UPDATE [TABLE] SET status = 9 WHERE id BETWEEN [START] AND [END]" > "$WORK/template.sql"
chunker --template="$WORK/template.sql" --chunk=10000 --dry-run > "$WORK/out.log" 2>&1
check "dry run changes nothing" "$(checksum foo)" "$(checksum foo_seed)"

# Running the same idempotent template twice: the second run changes nothing.
reset_tables
echo "UPDATE [TABLE] SET status = 9 WHERE id BETWEEN [START] AND [END] AND status = 1" > "$WORK/template.sql"
chunker --template="$WORK/template.sql" --chunk=10000 > /dev/null 2>&1
chunker --template="$WORK/template.sql" --chunk=10000 > "$WORK/out.log" 2>&1
got=$(rows_affected "$WORK/out.log")
check "second run affects 0 rows" "$got" 0

# Interrupt with SIGINT between chunks, then run again to finish.
reset_tables
sql "UPDATE foo_expected SET status = 9 WHERE status = 1"
# exec, so $! is the binary and not a subshell, which ignores SIGINT.
(exec "$BIN" --host="$MYSQL_HOST" --port="$MYSQL_PORT" --user="$MYSQL_USER" --schema="$SCHEMA" \
	--table=foo --key=id --template="$WORK/template.sql" --chunk=5000 --sleep=0.3 > "$WORK/out.log" 2>&1) &
pid=$!
sleep 3
kill -INT "$pid"
code=0
wait "$pid" || code=$?
partial=$(sql "SELECT COUNT(*) FROM foo WHERE status = 9")
total=$(sql "SELECT COUNT(*) FROM foo_expected WHERE status = 9")
if [[ $code -ne 1 ]] || ! grep -q "Interrupted" "$WORK/out.log"; then
	fail "interrupt" "exit code $code"
	cat "$WORK/out.log"
elif [[ $partial -eq 0 || $partial -ge $total ]]; then
	fail "interrupt" "$partial of $total rows changed, expected a part"
else
	pass "interrupt stops the run ($partial of $total rows changed)"
	chunker --template="$WORK/template.sql" --chunk=5000 > "$WORK/out.log" 2>&1
	compare "run again after interrupt" "$((total - partial))" "$WORK/out.log"
fi

# Empty table: nothing to do, exit 0.
if out=$(chunker --table=nothing --template="$WORK/template.sql" 2>&1) && grep -q "is empty, nothing to do" <<< "$out"; then
	pass "empty table"
else
	fail "empty table" "$out"
fi

sql "DROP DATABASE $SCHEMA"

if [[ $FAILED -ne 0 ]]; then
	echo "== FAILED"
	exit 1
fi
echo "== OK"
