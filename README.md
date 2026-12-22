# mysql-chunker

[![Test](https://github.com/nicola-strappazzon/mysql-chunker/actions/workflows/test.yaml/badge.svg?branch=main)](https://github.com/nicola-strappazzon/mysql-chunker/actions/workflows/test.yaml)
[![Latest Release](https://img.shields.io/github/release/nicola-strappazzon/mysql-chunker)](https://github.com/nicola-strappazzon/mysql-chunker/releases)

MySQL Tool to modify big lot of data on table without blocking. The secret is modify by chunks and wait between chunks.

## Installation

### macOS

Using [Homebrew](https://brew.sh/):

```bash
brew install nicola-strappazzon/tap/mysql-chunker
```

The Homebrew cask automatically removes the macOS quarantine attribute from the
installed binary. No manual `xattr` command is needed. This applies only on macOS.

### Linux

```bash
curl -sL https://github.com/nicola-strappazzon/mysql-chunker/releases/latest/download/mysql-chunker_linux_amd64.tar.gz | tar -xz
sudo mv mysql-chunker /usr/local/bin/mysql-chunker
```

For ARM, replace `amd64` with `arm64`.

### From source

Requires Go 1.26 or later:

```bash
go install github.com/nicola-strappazzon/mysql-chunker@latest
```

Or build it from a clone:

```bash
go build -o mysql-chunker .
```

## Usage

We have two cases to modify data:

### Case 1: chunks by primary key range

```
export MYSQL_PWD=admin
./mysql-chunker --host=127.0.0.1 \
                --user=root \
                --schema=demo \
                --table=foo \
                --key=id \
                --template=examples/template_1.tsql \
                --chunk=100 \
                --sleep=0.2
```

`--start` and `--end` limit the range of IDs, both inclusive. They are applied
inside the first and last chunk too, so no row outside the range is touched.
Use `--start` to resume an interrupted run.

### Case 2: chunks from a file of IDs

```
./mysql-chunker --host=127.0.0.1 \
                --user=root \
                --ask-pass \
                --schema=demo \
                --table=foo \
                --fileids=examples/ids.txt \
                --template=examples/template_2.tsql \
                --chunk=100 \
                --sleep=0.2
```

Non-numeric lines are ignored. The last batch can be smaller than `--chunk`.
In this mode `--start` and `--end` are positions in the file and skip whole batches.

## Password

In order of priority: `--password`, `--ask-pass` (prompt) and the `MYSQL_PWD`
environment variable. `--password` is visible in the process list and in the
shell history; prefer the other two.

## Dry run

`--dry-run` prints the SQL of each chunk without executing it. Nothing is
locked or changed.

## Output

Each chunk prints one line after it runs, ending with the rows it affected
(`-` with `--dry-run`), and the run ends with the total:

```
2026/12/16 19:09:49 -- Chunk: 1/5,  20%, ETA: 00:00:00 (  1, 100), Rows affected: 67
2026/12/16 19:09:49 -- Chunk: 2/5,  40%, ETA: 00:00:00 (101, 200), Rows affected: 67
2026/12/16 19:09:49 -- Chunk Summary: Total rows affected: 134
```

## Count rows before changing them

The summary line `Total rows affected` counts the rows returned by a `SELECT`,
so a `SELECT` template with the same `WHERE` as the `UPDATE`/`DELETE` gives the
number of rows that will be changed:

```
SELECT id FROM [TABLE] WHERE id BETWEEN [START] AND [END] AND status <> 1
```

## Interrupt

Ctrl+C stops the run between chunks and prints the rows affected so far. Use
`--start` to resume.

## Notes

- Each chunk is one statement with autocommit.
- A chunk interrupted with Ctrl+C can still finish and commit on the server.
  Write templates that are safe to run twice, for example by repeating the
  condition that selects the rows to change.
- `--host` always connects over TCP, also with `localhost`.

## Development

```
go test ./...
```

The tests in `main_test.go` and `internal/mysql` need a MySQL server and are
skipped without one. Each test creates its own schema and drops it at the end:

```
MYSQL_TEST_DSN='root:admin@tcp(127.0.0.1:3306)/' go test -race ./...
```

With [Task](https://taskfile.dev): `task build` and `task tests`.

CI (`.github/workflows/test.yaml`) runs on every push: deadcode, gofmt, go vet,
build and the tests against a MySQL 8.4 service.

### End-to-end

`e2e/run.sh` runs the real binary against MySQL with 500000 rows (with holes
in the ids) and checks each scenario against the same change made in one
statement, without chunks: same rows at the end and same rows affected.
It covers range and file modes, odd chunk sizes, `--start`/`--end`, `DELETE`,
`SELECT` counts, `--dry-run`, a second run, Ctrl+C and resume, and an empty
table. CI runs it on every push; locally:

```
MYSQL_PWD=admin task e2e
```

## Release

Push a tag `v*` and `.github/workflows/release.yml` runs GoReleaser: binaries
for Linux and macOS (amd64, arm64), `tar.gz` archives and checksums on the
GitHub release, and the cask in `nicola-strappazzon/homebrew-tap`. The version shown in `--help` comes from the tag.

```
git tag v0.5.0
git push origin v0.5.0
```

The workflow needs the `Release` environment with a `GH_TOKEN` secret that
can write to this repo and to `nicola-strappazzon/homebrew-tap`.

Try it locally with `goreleaser release --snapshot --clean`.

Code layout:

- `main.go`, `flags.go`: command line and wiring.
- `internal/chunker`: chunk plan, IDs file, SQL template and the loop. No MySQL.
- `internal/logger`: log lines.
- `internal/mysql`: MySQL executor.

## Release validation

The [Release Check workflow](.github/workflows/release-check.yml) validates the
GoReleaser configuration, builds a snapshot, and installs its generated cask in a
temporary Homebrew prefix on macOS. It checks that quarantine is removed and the
CLI starts successfully, without publishing a release or changing existing
Homebrew installations.
