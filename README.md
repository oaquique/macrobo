# macrobo

Fast, multi-threaded file replication tool for macOS.

macrobo copies files in parallel using multiple threads, supports mirroring, retry on failure, APFS clonefile acceleration, and resumable transfers.

## Install

```bash
brew tap oaquique/tap
brew install macrobo
```

## Usage

```bash
macrobo <source> <destination> [options]
```

### Examples

```bash
# Basic copy
macrobo ~/Documents ~/Backup/Documents

# Mirror (copy + delete extras at destination)
macrobo /source /dest --mirror

# Multi-threaded with exclusions
macrobo /source /dest --threads 16 --exclude-dirs .git node_modules

# Only delete destination files that aren't in the source (copies nothing)
macrobo /source /dest --purge

# Dry run: list every file a mirror would copy and delete, changing nothing
macrobo /source /dest --mirror --dry-run

# Move files instead of copying
macrobo /source /dest --move
```

### Options

| Option | Description |
|---|---|
| `--mirror` | Copy, then delete what's at the destination but not in the source |
| `--purge` | Only delete destination files that aren't in the source; copies nothing |
| `--allow-mass-delete` | Let `--mirror` or `--purge` run from an empty source or delete more than half the destination |
| `--skip-hidden` | Skip hidden files and folders (names starting with a dot); they're copied by default |
| `--exclude-older` | Only copy if source is newer |
| `--exclude-extra` | Don't delete extra files at destination |
| `--include-same` | Copy files even if identical at destination |
| `-c, --checksum` | When size matches but dates differ, compare samples of the contents (start, middle, end) instead of copying; files whose samples match get the source's date, so later runs take them as identical. A change between the samples is missed; `--checksum-full` catches it |
| `--checksum-full` | Compare every byte of every file with the same size, even when the dates match (slower, certain) |
| `--verify` | Verify copied files by comparing full SHA256 checksums, reading each copy back from the disk |
| `-t, --threads N` | Parallel copy threads (default: 8) |
| `--bwlimit` | Bandwidth limit (e.g., `50M` for 50 MB/s, `0` for unlimited) |
| `-r, --retry N` | Retries on failure (default: 3) |
| `-w, --wait N` | Wait between retries in seconds (default: 5) |
| `--exclude-files` | File patterns to exclude (e.g., `*.tmp *.log`); only `*` and `?` are special |
| `--exclude-dirs` | Directory names to exclude (e.g., `.git node_modules`); a trailing `/` is ignored |
| `--include-files` | Only include matching file patterns |
| `--max-size` | Maximum file size (e.g., `100M`, `1.5G`, `10MB`; 1K is 1,000 bytes) |
| `--min-size` | Minimum file size (e.g., `1K`, `1MB`) |
| `--move` | Move files (see [Moves](#moves)) |
| `--move-all` | Move files and directories (source folders are removed once empty) |
| `-l, --list, --dry-run` | List what would be copied and deleted, without changing anything |
| `--log PATH` | Log to file (overwrite). A file that isn't a macrobo log is never overwritten |
| `--log-append PATH` | Log to file (append) |
| `-v, --verbose` | Verbose output |
| `-q, --quiet` | Minimal output |
| `--progress MODE` | `bar` (default), `json`, or `none`. When the output goes to a file or a pipe, `bar` writes only finished lines, with no live display. `json` writes one event per line, including `file_failed` (`path`, `error`) and a `summary` with a `failed` count |
| `-s, --no-empty` | Skip empty directories |
| `-e, --include-empty` | Include empty directories (default) |
| `--config PATH` | Read options from a [config file](#config-files) |
| `--job NAME` | Run a named job from `~/.config/macrobo/<name>.conf` |
| `--no-resume` | Disable resume for interrupted copies |
| `--no-attributes` | Don't copy file attributes (timestamps and permissions) |
| `--no-timestamps` | Don't preserve timestamps |
| `--no-permissions` | Don't preserve POSIX permissions |
| `--no-xattr` | Don't copy extended attributes |

### Config files

One `option: value` per line: any long option name above, except `--config` and `--job`, without the dashes, plus `source` and `destination`. Options that take no value are set with `true` or `false`, and lists are separated by spaces. Comments go on their own line, starting with `#`. An option given on the command line wins over the file, but one that is `true` in the file can't be turned off there. An unknown or repeated setting, or a value that can't be read, stops the run before anything is done.

```
source: ~/Photos
destination: /Volumes/NAS/Photos
mirror: true
exclude-dirs: .git node_modules
wait: 10
```

## What is copied

- Files, with their dates, permissions, extended attributes, access lists and hidden and locked flags. `--no-timestamps`, `--no-permissions` and `--no-xattr` leave those out, for folders too.
- Folders. Their permissions, extended attributes and dates are set after the copy, when the run creates or changes them or when their date or permissions differ.
- Symbolic links, as links with their target unchanged; they're never followed. A volume that can't hold links reports each as a failure.
- Sparse files stay sparse where the destination can.
- Pipes, sockets and devices are skipped with a warning. `.macrobo-partial` files in the source are never copied or moved. On FAT, exFAT and NFS, macOS keeps a file's attributes in a second file named `._name`; such a file is left to the disk. Other `._` files are copied like any file.

A file of the same size is taken as unchanged when the dates are within 2 seconds on FAT and exFAT, within 1 second when the destination stores whole seconds, and within 0.011 seconds otherwise.

An existing file stays until its new copy is complete: the copy is written under a temporary name and then renamed. Only a small file that isn't at the destination yet is written directly. A file that changes while it's being copied is tried again, then reported as a failure.

## Moves

`--move` and `--move-all` delete a source file only after its copy is complete and, with `--verify`, verified; a file that changed during the copy is never deleted. A file that's already identical at the destination is deleted from the source too: its size and date must match exactly, or else the full contents are compared. With `--verify`, `--checksum` or `--checksum-full`, the contents are always compared. If macrobo can't be sure that two network folders are different, the source file stays. In a name clash, every file of the clash stays in the source. Neither `--move` nor `--move-all` can be combined with `--mirror` or `--purge`.

## Safety

macrobo stops before listing anything when it can't write to the destination, for example the leftover folder of a share that isn't mounted, instead of failing on every file. It also refuses to copy a folder onto itself, and to run `--mirror`, `--purge` or a move when the source and destination are one inside the other; a plain copy into a folder inside the source leaves that folder out. It stops when the destination disappears during a run, and when the destination is full or read-only.

`--mirror` and `--purge` stop before copying or deleting anything when the source is empty (for example, a disk that isn't mounted) or when they would delete more than half of the destination. Add `--allow-mass-delete` to go ahead.

- When anything fails (a file can't be copied, a folder can't be read or created), nothing is deleted at the destination in that run; the next run without failures deletes the extras. Failures are reported even with `-q`.
- Names left out with `--exclude-dirs`, `--exclude-files` or `--skip-hidden` are left alone at the destination too. When the folder around them is gone from the source, they go with it.
- A plain copy never replaces a folder that isn't empty with a file, or a file with a folder; it reports a failure. A mirror replaces both, within the same limits.
- Nothing is written through a link inside the destination: where the source has a real folder, a real folder takes the link's place, and what the link pointed to isn't touched.

**Name clashes.** Most Mac disks and SMB shares ignore capital letters, and treat `ß` and `ss`, or an accented letter stored two ways, as the same. So two source names that differ only that way, such as `Song.m4a` and `song.m4a` copied from a NAS, are one name at the destination. macrobo copies the first in alphabetical order of the full path and leaves the other out, so nothing is overwritten and every run picks the same file. Folders whose names clash merge into one; only files whose names clash are left out, including a file whose name clashes with a folder's. The Compared line counts them, and the summary lists the first 10 files left out and the ones copied in their place; the log lists every one. `--progress json` reports each as a `name_clash` event. `--mirror` and `--purge` compare names the way the destination does, so they never delete a file that the source has under another spelling. Destinations that keep every name distinct are not affected. A name that differs only in capitals from the source's is renamed by a mirror and left as it is by a plain copy.

**Exit codes:** `0` done; `1` a file or folder failed, or the run couldn't start or go on; `3` done, but some files were left out for name clashes; `64` an unknown option, or a value of the wrong kind.

An interrupted copy of a file of 2 MB or more leaves a `.macrobo-partial` file beside the destination file, and the next run resumes it, unless the source changed after the partial file was written. The part already copied is first compared with the source byte by byte, and the copy continues from the first difference. Smaller files start over. When a later run finds the destination file already complete, it removes the leftover partial file. A partial file written to in the last 10 minutes is left alone, in case another copy is still writing it.

## License

[MIT](LICENSE)
