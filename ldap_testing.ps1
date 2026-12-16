using namespace System.DirectoryServices.Protocols

function Get-EdirSchema {
    param($Connection)

    if ($Cache:EdirSchema) { return $Cache:EdirSchema }

    # Find the schema DN (usually cn=schema)
    $root = $Connection.SendRequest([SearchRequest]::new('', '(objectClass=*)', 'Base', 'subschemaSubentry'))
    $schemaDn = $root.Entries[0].Attributes['subschemaSubentry'].GetValues([string])[0]

    $resp = $Connection.SendRequest(
        [SearchRequest]::new($schemaDn, '(objectClass=*)', 'Base', 'objectClasses', 'attributeTypes'))
    $e = $resp.Entries[0]

    # --- Object classes: name -> @{ Sup; Must; May } ---
    $classes = @{}
    foreach ($def in $e.Attributes['objectClasses'].GetValues([string])) {
        if ($def -notmatch "NAME\s+(?:'([^']+)'|\(\s*((?:'[^']+'\s*)+)\))") { continue }
        $names = if ($Matches[1]) { @($Matches[1]) }
                 else { [regex]::Matches($Matches[2], "'([^']+)'") | ForEach-Object { $_.Groups[1].Value } }

        $sup = @(); $must = @(); $may = @()
        if ($def -match 'SUP\s+(?:\(([^)]*)\)|([\w-]+))') {
            $sup = ($Matches[1] + ' ' + $Matches[2]) -split '[\s$]+' | Where-Object { $_ }
        }
        if ($def -match 'MUST\s*(?:\(([^)]*)\)|([\w-]+))') {
            $must = ($Matches[1] + ' ' + $Matches[2]) -split '[\s$]+' | Where-Object { $_ }
        }
        if ($def -match 'MAY\s*(?:\(([^)]*)\)|([\w-]+))') {
            $may = ($Matches[1] + ' ' + $Matches[2]) -split '[\s$]+' | Where-Object { $_ }
        }
        foreach ($n in $names) {
            $classes[$n.ToLower()] = @{ Sup = $sup; Must = $must; May = $may }
        }
    }

    # --- Attribute types we should never offer for editing ---
    $noUserMod = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($def in $e.Attributes['attributeTypes'].GetValues([string])) {
        if ($def -match 'NO-USER-MODIFICATION' -and
            $def -match "NAME\s+(?:'([^']+)'|\(\s*((?:'[^']+'\s*)+)\))") {
            $names = if ($Matches[1]) { @($Matches[1]) }
                     else { [regex]::Matches($Matches[2], "'([^']+)'") | ForEach-Object { $_.Groups[1].Value } }
            $names | ForEach-Object { [void]$noUserMod.Add($_) }
        }
    }

    $Cache:EdirSchema = @{ Classes = $classes; NoUserMod = $noUserMod }
    $Cache:EdirSchema
}

function Get-EdirClassAttributes {
    param($Schema, [string[]]$ObjectClass)

    $seen = @{}; $must = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $may  = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $queue = [System.Collections.Generic.Queue[string]]::new()
    $ObjectClass | ForEach-Object { $queue.Enqueue($_) }

    while ($queue.Count) {
        $c = $queue.Dequeue().ToLower()
        if ($seen[$c] -or -not $Schema.Classes[$c]) { continue }
        $seen[$c] = $true
        $def = $Schema.Classes[$c]
        $def.Must | ForEach-Object { [void]$must.Add($_) }
        $def.May  | ForEach-Object { [void]$may.Add($_) }
        $def.Sup  | ForEach-Object { $queue.Enqueue($_) }   # walk the superclass chain
    }
    [pscustomobject]@{ Must = $must; May = $may }
}


function Get-EdirAttributeAccess {
    param(
        $Connection,
        [string]$TargetDn,
        [string]$TrusteeDn,
        [string[]]$ObjectClass,      # the target's objectClass values
        [string[]]$ExistingAttrs,    # names of attributes Get-LdapObject returned
        [string[]]$Only              # optional: limit to attributes your form exposes
    )

    $schema = Get-EdirSchema -Connection $Connection
    $cls    = Get-EdirClassAttributes -Schema $schema -ObjectClass $ObjectClass

    $candidates = @($cls.Must) + @($cls.May) | Sort-Object -Unique |
        Where-Object { -not $schema.NoUserMod.Contains($_) -and $_ -ne 'objectClass' }

    if ($Only) { $candidates = $candidates | Where-Object { $_ -in $Only } }

    foreach ($attr in $candidates) {
        $r = Get-EdirEffectiveRights -Connection $Connection -TargetDn $TargetDn `
                                     -TrusteeDn $TrusteeDn -Attribute $attr
        [pscustomobject]@{
            Attribute = $attr
            HasValue  = $ExistingAttrs -contains $attr     # case-insensitive
            Required  = $cls.Must.Contains($attr)
            CanRead   = $r.CanRead
            CanWrite  = $r.CanWrite
        }
    }
}


$target = Get-LdapObject -Dn $targetDn          # your existing function
$access = Get-EdirAttributeAccess -Connection $conn -TargetDn $targetDn `
            -TrusteeDn $signedInUserDn `
            -ObjectClass $target.objectClass `
            -ExistingAttrs $target.PSObject.Properties.Name

$editable   = $access | Where-Object { $_.CanWrite -and $_.HasValue }       # edit existing values
$settable   = $access | Where-Object { $_.CanWrite -and -not $_.HasValue }  # empty, but user may populate
$readOnly   = $access | Where-Object { $_.CanRead  -and -not $_.CanWrite }
