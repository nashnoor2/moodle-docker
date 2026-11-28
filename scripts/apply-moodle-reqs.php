#!/usr/bin/env php
<?php
/**
 * Reads Moodle's composer.json and admin/environment.xml inside the Docker build,
 * detects missing PHP extensions, configures Apache's DocumentRoot for either
 * Moodle 5.1+ (/public + /r.php) or legacy layouts, and generates
 * 90-moodle-requirements.ini for any raised PHP_SETTINGS minimums.
 */

declare(strict_types=1);

if ($argc < 3) {
    fwrite(STDERR, "Usage: apply-moodle-reqs.php <moodle_dir> <missing_exts_out>\n");
    exit(1);
}

$moodleDir = rtrim($argv[1], '/');
$missingExtsFile = $argv[2];

function parseTargetMajorMinor(string $versionStr): ?array {
    if (preg_match('/(\d+)\.(\d+)/', $versionStr, $m)) {
        return [(int)$m[1], (int)$m[2]];
    }
    return null;
}

function cmpMajorMinor(array $a, array $b): int {
    return ($a[0] <=> $b[0]) ?: ($a[1] <=> $b[1]);
}

function selectMoodleNode(SimpleXMLElement $xml, string $moodleVersionEnv): SimpleXMLElement {
    $nodes = $xml->xpath('/COMPATIBILITY_MATRIX/MOODLE');
    if (!$nodes || count($nodes) === 0) {
        throw new RuntimeException('No <MOODLE> blocks found in environment.xml');
    }

    $targetMM = parseTargetMajorMinor($moodleVersionEnv);
    if ($targetMM !== null) {
        $targetStr = $targetMM[0] . '.' . $targetMM[1];
        foreach ($nodes as $node) {
            if ((string)$node['version'] === $targetStr) {
                return $node;
            }
        }
        $best = null;
        $bestMM = null;
        foreach ($nodes as $node) {
            $mm = parseTargetMajorMinor((string)$node['version']);
            if ($mm !== null && cmpMajorMinor($mm, $targetMM) <= 0) {
                if ($bestMM === null || cmpMajorMinor($mm, $bestMM) >= 0) {
                    $bestMM = $mm;
                    $best = $node;
                }
            }
        }
        if ($best !== null) {
            return $best;
        }
    }

    return $nodes[count($nodes) - 1];
}

function parseIniBytes(string $val): ?int {
    $val = trim($val);
    if ($val === '' || $val === '-1') {
        return $val === '-1' ? PHP_INT_MAX : null;
    }
    if (!preg_match('/^(-?\d+)\s*([kmgKMG]?)$/', $val, $m)) {
        return null;
    }
    $num = (int)$m[1];
    switch (strtolower($m[2])) {
        case 'g':
            return $num * 1024 * 1024 * 1024;
        case 'm':
            return $num * 1024 * 1024;
        case 'k':
            return $num * 1024;
        default:
            return $num;
    }
}

function normalizeLoadedExtensionMap(): array {
    $map = [];
    foreach (get_loaded_extensions() as $loaded) {
        $low = strtolower($loaded);
        $map[$low] = true;
        if ($low === 'zend opcache') {
            $map['opcache'] = true;
        }
    }
    return $map;
}

$composerPath = $moodleDir . '/composer.json';
if (!is_file($composerPath)) {
    fwrite(STDERR, "ERROR: composer.json not found at {$composerPath}\n");
    exit(1);
}
$composer = json_decode(file_get_contents($composerPath), true, 512, JSON_THROW_ON_ERROR);

$envXmlPath = is_file($moodleDir . '/public/admin/environment.xml')
    ? $moodleDir . '/public/admin/environment.xml'
    : $moodleDir . '/admin/environment.xml';

if (!is_file($envXmlPath)) {
    fwrite(STDERR, "ERROR: environment.xml not found under {$moodleDir}\n");
    exit(1);
}
$envXml = simplexml_load_file($envXmlPath);
if ($envXml === false) {
    fwrite(STDERR, "ERROR: Failed to parse {$envXmlPath}\n");
    exit(1);
}

$moodleVersionEnv = getenv('MOODLE_VERSION') ?: '';
$moodleNode = selectMoodleNode($envXml, $moodleVersionEnv);

// 1. Collect required & optional PHP extensions from composer.json + environment.xml + stack baseline
$desiredExts = [
    'mysqli'    => true,
    'pdo_mysql' => true,
    'opcache'   => true,
    'exif'      => true,
    'gd'        => true,
    'intl'      => true,
    'soap'      => true,
    'zip'       => true,
];

$ignoredDbExts = ['pgsql' => true, 'pdo_pgsql' => true, 'sqlsrv' => true, 'oci8' => true];
foreach (array_keys($composer['require'] ?? []) as $pkg) {
    if (str_starts_with($pkg, 'ext-')) {
        $ext = strtolower(substr($pkg, 4));
        if (!isset($ignoredDbExts[$ext])) {
            $desiredExts[$ext] = true;
        }
    }
}

if (isset($moodleNode->PHP_EXTENSIONS->PHP_EXTENSION)) {
    foreach ($moodleNode->PHP_EXTENSIONS->PHP_EXTENSION as $extNode) {
        $ext = strtolower(trim((string)$extNode['name']));
        if ($ext !== '' && !isset($ignoredDbExts[$ext])) {
            $desiredExts[$ext] = true;
        }
    }
}

$coreOnlyBuiltins = [
    'core' => true,
    'date' => true,
    'libxml' => true,
    'pcre' => true,
    'spl' => true,
    'standard' => true,
    'json' => true,
    'random' => true,
];
$loadedMap = normalizeLoadedExtensionMap();
$missingExts = [];
foreach (array_keys($desiredExts) as $ext) {
    if (isset($coreOnlyBuiltins[$ext]) || isset($loadedMap[$ext])) {
        continue;
    }
    $missingExts[] = $ext;
}
sort($missingExts);
file_put_contents($missingExtsFile, implode(' ', $missingExts) . (empty($missingExts) ? '' : "\n"));
fwrite(STDOUT, '[apply-moodle-reqs] Missing PHP extensions to install: ' . (empty($missingExts) ? 'none' : implode(' ', $missingExts)) . "\n");

// 2. Enforce PHP_SETTINGS minimums in 90-moodle-requirements.ini without lowering custom baseline settings
$iniLines = ["; Auto-generated from Moodle environment.xml during Docker build"];
if (isset($moodleNode->PHP_SETTINGS->PHP_SETTING)) {
    foreach ($moodleNode->PHP_SETTINGS->PHP_SETTING as $settingNode) {
        $name = trim((string)$settingNode['name']);
        $reqVal = trim((string)$settingNode['value']);
        if ($name === '' || $reqVal === '') {
            continue;
        }
        $curVal = ini_get($name);
        $curStr = $curVal === false ? '' : trim((string)$curVal);

        $reqBytes = parseIniBytes($reqVal);
        $curBytes = parseIniBytes($curStr);
        $needsUpdate = false;
        if ($reqBytes !== null && $curBytes !== null) {
            if ($curBytes < $reqBytes) {
                $needsUpdate = true;
            }
        } elseif ($curStr === '' || strtolower($curStr) !== strtolower($reqVal)) {
            // Only override boolean/scalar flags if unset or explicitly off when '1' is wanted
            if ($reqVal === '1' && ($curStr === '' || $curStr === '0' || strtolower($curStr) === 'off')) {
                $needsUpdate = true;
            } elseif ($reqVal !== '1' && $curStr === '') {
                $needsUpdate = true;
            }
        }

        if ($needsUpdate) {
            $iniLines[] = "{$name} = {$reqVal}";
            fwrite(STDOUT, "[apply-moodle-reqs] Raising PHP setting {$name} = {$reqVal} (was '{$curStr}')\n");
        }
    }
}
file_put_contents('/usr/local/etc/php/conf.d/90-moodle-requirements.ini', implode("\n", $iniLines) . "\n");

// 3. Auto-adapt Apache DocumentRoot for Moodle 5.1+ (/public + /r.php) vs legacy (<= 5.0 root)
$apacheConfPath = '/etc/apache2/sites-available/000-default.conf';
$hasPublicRouter = is_file($moodleDir . '/public/r.php');
if (is_file($apacheConfPath) && !$hasPublicRouter) {
    $apacheConf = file_get_contents($apacheConfPath);
    $apacheConf = str_replace('/var/www/html/public', '/var/www/html', $apacheConf);
    $apacheConf = preg_replace('/^\s*FallbackResource\s+\/r\.php\s*\R/m', '', $apacheConf);
    file_put_contents($apacheConfPath, $apacheConf);
    fwrite(STDOUT, "[apply-moodle-reqs] Configured Apache for legacy root docroot (/var/www/html)\n");
} else {
    fwrite(STDOUT, "[apply-moodle-reqs] Configured Apache for Moodle 5.1+ /public router (/var/www/html/public)\n");
}
