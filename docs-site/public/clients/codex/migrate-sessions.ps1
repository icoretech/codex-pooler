function Move-CodexSessions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9._-]+\z')][string]$ToProvider,
        [string]$SqliteHome = $env:CODEX_SQLITE_HOME,
        [switch]$Apply
    )
    $ErrorActionPreference = 'Stop'
    if ($ToProvider -eq 'openai') { throw 'Choose the destination provider ID.' }
    $homeDir = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
    $config = Join-Path $homeDir 'config.toml'
    if (!$PSBoundParameters.ContainsKey('SqliteHome') -and [IO.File]::Exists($config) -and
        (Select-String -LiteralPath $config -Pattern '^\s*sqlite_home\s*=' -Quiet)) {
        throw 'Pass the sqlite_home directory from config.toml with -SqliteHome.'
    }
    if (!$SqliteHome) { $SqliteHome = $homeDir }
    $dbPath = Join-Path $SqliteHome 'state_5.sqlite'
    if (![IO.File]::Exists($dbPath)) { throw 'Missing state_5.sqlite. Check CODEX_HOME and -SqliteHome.' }

    # Use the Windows SQLite engine. Open an existing database only.
    if (!('PoolerSessionDb' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
public sealed class PoolerSessionDb : IDisposable {
    const string Lib = "winsqlite3.dll";
    IntPtr db;
    [DllImport(Lib)] static extern int sqlite3_open_v2(byte[] file, out IntPtr db, int flags, IntPtr vfs);
    [DllImport(Lib)] static extern int sqlite3_close(IntPtr db);
    [DllImport(Lib)] static extern IntPtr sqlite3_errmsg16(IntPtr db);
    [DllImport(Lib)] static extern int sqlite3_prepare16_v2(IntPtr db, [MarshalAs(UnmanagedType.LPWStr)] string sql, int n, out IntPtr stmt, IntPtr tail);
    [DllImport(Lib)] static extern int sqlite3_step(IntPtr stmt);
    [DllImport(Lib)] static extern IntPtr sqlite3_column_text16(IntPtr stmt, int col);
    [DllImport(Lib)] static extern int sqlite3_finalize(IntPtr stmt);
    public PoolerSessionDb(string path, bool write) {
        if (sqlite3_open_v2(Encoding.UTF8.GetBytes(path + "\0"), out db, write ? 2 : 1, IntPtr.Zero) != 0) {
            Dispose();
            throw new Exception("Cannot open the state database.");
        }
    }
    public string Run(string sql) {
        IntPtr stmt;
        if (sqlite3_prepare16_v2(db, sql, -1, out stmt, IntPtr.Zero) != 0)
            throw new Exception(Marshal.PtrToStringUni(sqlite3_errmsg16(db)));
        try {
            int rc = sqlite3_step(stmt);
            if (rc == 100) return Marshal.PtrToStringUni(sqlite3_column_text16(stmt, 0));
            if (rc != 101) throw new Exception(Marshal.PtrToStringUni(sqlite3_errmsg16(db)));
            return null;
        } finally { sqlite3_finalize(stmt); }
    }
    public void Dispose() {
        if (db != IntPtr.Zero) sqlite3_close(db);
        db = IntPtr.Zero;
    }
}
'@
    }

    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    function Read-Header($stream) {
        $reader = [IO.StreamReader]::new($stream, $utf8, $false, 4096, $true)
        try { $reader.ReadLine() } finally { $reader.Dispose() }
    }

    function Get-NewHeader($line) {
        $pattern = '("model_provider"\s*:\s*)"openai"'
        if ([regex]::Matches($line, $pattern).Count -ne 1) { throw 'Ambiguous provider field.' }
        $next = $line -creplace $pattern, ('$1"' + $ToProvider + '"')
        try { $parsed = ConvertFrom-Json -InputObject $next.TrimStart([char]0xfeff) }
        catch { throw 'Invalid provider field.' }
        if ($parsed.payload.model_provider -cne $ToProvider) { throw 'Unexpected provider field.' }
        return $next
    }

    function Get-Rollouts($dir) {
        if ([IO.File]::GetAttributes($dir) -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Linked session directory found.'
        }
        foreach ($entry in Get-ChildItem -Force -LiteralPath $dir) {
            if ($entry.PSIsContainer) { Get-Rollouts $entry.FullName }
            elseif ($entry.Name -like '*.jsonl.zst') { throw 'Compressed sessions found. Nothing was changed.' }
            elseif ($entry.Extension -eq '.jsonl') {
                if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked session file found.' }
                $entry
            }
        }
    }

    $changes = [Collections.Generic.List[object]]::new()
    $db = [PoolerSessionDb]::new($dbPath, $Apply.IsPresent)
    $committed = $false
    try {
        $begin = if ($Apply) { 'BEGIN IMMEDIATE' } else { 'BEGIN' }
        $null = $db.Run($begin)
        $remaining = [int]$db.Run("SELECT count(*) FROM threads WHERE model_provider='openai'")
        $seen = @{}
        $roots = @('sessions', 'archived_sessions') | ForEach-Object { Join-Path $homeDir $_ }
        if (!($roots | Where-Object { [IO.Directory]::Exists($_) })) { throw 'No session directory found.' }
        foreach ($root in $roots) {
            if (![IO.Directory]::Exists($root)) { continue }
            foreach ($file in Get-Rollouts $root) {
                $inputFile = $file.OpenRead()
                try { $line = Read-Header $inputFile } finally { $inputFile.Dispose() }
                if (!$line) { continue }
                try { $record = ConvertFrom-Json -InputObject $line.TrimStart([char]0xfeff) }
                catch { throw 'Invalid session header. Nothing was changed.' }
                if ($record.type -cne 'session_meta') { continue }
                $id = $record.payload.id
                if ($id -isnot [string] -or $id -cnotmatch '^[a-zA-Z0-9_-]+\z') { throw 'Invalid thread ID.' }
                $provider = $record.payload.model_provider
                $stored = $db.Run("SELECT model_provider FROM threads WHERE id='$id'")
                if ($provider -cne 'openai' -and $stored -cne 'openai') { continue }
                if ($seen.ContainsKey($id)) { throw 'Duplicate thread ID.' }
                $seen[$id] = $true
                if ($provider -cnotin @('openai', $ToProvider) -or $stored -cnotin @('openai', $ToProvider)) {
                    throw 'Missing thread or conflicting provider. Check the selected database and provider ID.'
                }
                if ($stored -ceq 'openai') { $remaining-- }
                $indexed = $db.Run("SELECT rollout_path FROM threads WHERE id='$id'")
                if ($indexed.StartsWith('\\?\')) { $indexed = $indexed.Substring(4) }
                if ($indexed -ne $file.FullName) { throw 'Session path differs from the index. Check the selected database.' }
                if ($provider -ceq 'openai') { $null = Get-NewHeader $line }
                $changes.Add([pscustomobject]@{
                    File = $file; Id = $id; Stored = $stored; Provider = $provider
                    Length = $file.Length; Modified = $file.LastWriteTimeUtc
                    Temp = $null; Backup = $null
                })
            }
        }
        if ($remaining) { throw "Missing session files for $remaining openai threads. Check the selected paths." }
        Write-Output "openai -> $ToProvider : $($changes.Count) sessions"
        if (!$Apply) { Write-Output 'Preview only. No sessions changed.'; return }
        if (!$changes.Count) { return }

        $backupDir = Join-Path $homeDir ('provider-backup-' + [guid]::NewGuid().ToString('N'))
        $null = [IO.Directory]::CreateDirectory($backupDir)
        Write-Output "Backup: $backupDir"
        $changes | Select-Object Id, Stored, Provider, @{n='Path';e={$_.File.FullName}} |
            Export-Csv -LiteralPath (Join-Path $backupDir 'threads.csv') -NoTypeInformation -Encoding UTF8

        # Stage each changed header and stream the rest verbatim, including line endings.
        foreach ($item in $changes) {
            if ($item.Provider -cne 'openai') { continue }
            $path = $item.File.FullName
            $tmp = Join-Path $item.File.DirectoryName ([guid]::NewGuid().ToString('N') + '.tmp')
            $src = [IO.File]::OpenRead($path)
            try {
                $before = Read-Header $src
                $after = Get-NewHeader $before
                $src.Position = $utf8.GetByteCount($before)
                $dst = [IO.File]::Open($tmp, 'CreateNew', 'Write', 'None')
                $item.Temp = $tmp
                try {
                    $bytes = $utf8.GetBytes($after)
                    $dst.Write($bytes, 0, $bytes.Length)
                    $src.CopyTo($dst)
                    $dst.Flush($true)
                } finally { $dst.Dispose() }
            } finally { $src.Dispose() }
        }

        foreach ($item in $changes) {
            if ($item.Stored -ceq 'openai') {
                $null = $db.Run("UPDATE threads SET model_provider='$ToProvider' WHERE id='$($item.Id)' AND model_provider='openai'")
            }
        }
        foreach ($item in $changes) {
            if ($db.Run("SELECT model_provider FROM threads WHERE id='$($item.Id)'") -cne $ToProvider) {
                throw 'Database verification failed.'
            }
            $item.File.Refresh()
            if ($item.File.Length -ne $item.Length -or $item.File.LastWriteTimeUtc -ne $item.Modified) {
                throw 'Session changed during migration.'
            }
            if ($item.Temp) {
                $path = $item.File.FullName
                $backup = Join-Path $backupDir "thread-$($item.Id).jsonl"
                [IO.File]::Replace($item.Temp, $path, $backup)
                $item.Backup = $backup
            }
            $check = $item.File.OpenRead()
            try {
                $saved = ConvertFrom-Json -InputObject (Read-Header $check).TrimStart([char]0xfeff)
                if ($saved.payload.id -cne $item.Id -or $saved.payload.model_provider -cne $ToProvider) {
                    throw 'Session metadata did not match.'
                }
            } finally { $check.Dispose() }
        }
        $null = $db.Run('COMMIT')
        $committed = $true
        Write-Output 'Migration verified.'
    } finally {
        try {
            # Closing without COMMIT also rolls back the database.
            $restoreFailed = $false
            foreach ($item in $changes) {
                try {
                    if (!$committed -and $item.Backup) {
                        [IO.File]::Replace($item.Backup, $item.File.FullName, $item.Temp)
                    }
                    if ($item.Temp -and [IO.File]::Exists($item.Temp)) { [IO.File]::Delete($item.Temp) }
                } catch { $restoreFailed = $true }
            }
            if ($restoreFailed) { throw "Recovery incomplete. Keep Codex closed and check $backupDir." }
        } finally { $db.Dispose() }
    }
}
