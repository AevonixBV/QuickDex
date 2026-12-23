# QuickDex wrapper for PowerShell (Windows PowerShell 5.1 and PowerShell 7+).
#
# Why this file exists next to quickdex.bat: a .bat can only run inside cmd.exe, so
# PowerShell starts it as `cmd.exe /c "quickdex.bat grep a|b"`. PowerShell 5.1 only
# double-quotes an argument that contains a space, so cmd.exe gets `a|b` bare, reads the
# `|` as a pipe and tries to run `b`. That happens before the first line of the .bat
# runs, so no change inside the .bat can catch it. The same goes for & < > ^.
#
# PowerShell picks a .ps1 before a .bat with the same name in the same PATH directory, so
# with bin/ on PATH this file runs instead and cmd.exe never sees the command line.
#
# It must not call `php` by name either: on a Herd box that is php.bat, another cmd.exe
# shim (`php.exe %*`), and the pipe would break there instead. So it resolves php.exe
# once and calls it directly.

<#
.SYNOPSIS
Return the path of a real php executable, never a .bat/.cmd shim.

.DESCRIPTION
Order: $env:QUICKDEX_PHP, then a php.exe on PATH, then the php shim's own PHP_BINARY.
The last is cached in %LOCALAPPDATA%\quickdex\php-path.txt with the shim's path and
LastWriteTime, so a Herd PHP version switch (which rewrites php.bat) invalidates it.
Asking the shim costs a php start (~75 ms), so caching keeps every query at one start.
#>
function Resolve-QuickdexPhp {
    if ($env:QUICKDEX_PHP) {
        return $env:QUICKDEX_PHP
    }

    $candidates = @(Get-Command php -All -CommandType Application -ErrorAction SilentlyContinue)
    $exe = $candidates | Where-Object { $_.Extension -eq '.exe' } | Select-Object -First 1
    if ($exe) {
        return $exe.Source
    }

    $shim = $candidates | Select-Object -First 1
    if (-not $shim) {
        throw 'QuickDex could not find php on PATH. Install PHP or set QUICKDEX_PHP to the full path of php.exe.'
    }

    $cacheDir = Join-Path $env:LOCALAPPDATA 'quickdex'
    $cacheFile = Join-Path $cacheDir 'php-path.txt'
    $stamp = '{0}|{1}' -f $shim.Source, (Get-Item -LiteralPath $shim.Source -ErrorAction Stop).LastWriteTimeUtc.Ticks

    if (Test-Path -LiteralPath $cacheFile) {
        $cached = @(Get-Content -LiteralPath $cacheFile)
        if ($cached.Count -ge 2 -and $cached[0] -eq $stamp -and (Test-Path -LiteralPath $cached[1])) {
            return $cached[1]
        }
    }

    # Safe to go through the shim here: these arguments hold no cmd.exe metacharacters.
    $binary = (& $shim.Source -r 'echo PHP_BINARY;' | Out-String).Trim()
    if (-not $binary -or -not (Test-Path -LiteralPath $binary)) {
        throw "QuickDex could not resolve php.exe behind $($shim.Source) (PHP_BINARY returned '$binary'). Set QUICKDEX_PHP to the full path of php.exe."
    }

    # A cache that cannot be written only costs the next call one more php start.
    try {
        New-Item -ItemType Directory -Force -Path $cacheDir -ErrorAction Stop | Out-Null
        Set-Content -LiteralPath $cacheFile -Value @($stamp, $binary) -Encoding ASCII -ErrorAction Stop
    } catch {
        Write-Warning "QuickDex could not cache the php path in ${cacheFile}: $($_.Exception.Message)"
    }

    return $binary
}

$php = Resolve-QuickdexPhp
$forward = @($args)

# `quickdex --% grep "a|b"` was the workaround while only the .bat existed. For a script,
# PowerShell passes --% through as an argument of its own and hands everything after it
# over as ONE raw string, quotes included. Drop the --% and split that string the way a
# command line would be split (double quotes group, and are removed), so old habits and
# old docs keep working.
$stop = [array]::IndexOf([object[]]$forward, '--%')
if ($stop -ge 0) {
    $before = @($forward | Select-Object -First $stop)
    $raw = (@($forward | Select-Object -Skip ($stop + 1)) -join ' ')
    $split = @([regex]::Matches($raw, '(?:"[^"]*"|[^\s"])+') | ForEach-Object { $_.Value.Replace('"', '') })
    $forward = @($before + $split)
}
# Index subcommand: quickdex index [root] [output.db] [--force]. Unlike the .bat, every
# remaining argument is forwarded, so --force may sit anywhere.
if ($forward.Count -gt 0 -and ($forward[0] -eq 'index' -or $forward[0] -eq 'build')) {
    $rest = @($forward | Select-Object -Skip 1)
    & $php (Join-Path $PSScriptRoot 'index.php') @rest
    exit $LASTEXITCODE
}

# Walk up from the current directory to the nearest quickdex.db, like git finds .git.
# An explicit QUICKDEX_DB from the caller wins, as the README documents.
#
# This script runs inside the caller's PowerShell process, so an environment variable set
# here would outlive the call (the .bat has setlocal for that; PowerShell has nothing like
# it). Restore the caller's value afterwards, or the next query from another project
# would silently hit this project's index.
$callerDb = $env:QUICKDEX_DB
if (-not $callerDb) {
    $dir = (Get-Location -PSProvider FileSystem).ProviderPath
    while ($dir) {
        $candidate = Join-Path $dir 'quickdex.db'
        if (Test-Path -LiteralPath $candidate) {
            $env:QUICKDEX_DB = $candidate
            break
        }
        $parent = Split-Path -Parent $dir
        if (-not $parent -or $parent -eq $dir) {
            break
        }
        $dir = $parent
    }
}

try {
    & $php (Join-Path $PSScriptRoot 'query.php') @forward
    $code = $LASTEXITCODE
} finally {
    $env:QUICKDEX_DB = $callerDb
}
exit $code