<?php
/** Protocolo heartbeat — manter igual a HEARTBEAT_PROTOCOL_VERSION em admin_heartbeat.php, admin_heartbeat_poll.php e check-heartbeat.php */
// > /home/xui/www/heartbeat.php; nano /home/xui/www/heartbeat.php
// Requer PHP 7.4+ (proc_open com array) e iputils-ping. Sem shell: cada ping é filho direto do PHP,
// com PID real, saída descartada e kill garantido — nada fica rodando depois da resposta.
const HEARTBEAT_PROTOCOL_VERSION = '4.3';

// Tetos de proteção: sem eles, um pedido com o segredo vira fork bomb e usa o servidor como refletor de ICMP.
const HB_MAX_BODY_BYTES = 65536;
const HB_MAX_TARGETS = 32;
const HB_MAX_PAIRS = 1024;
// O painel manda 4 provedores por pedido: 128 cobre até 32 IPs locais numa leva só (um ping ≈ 1 MB).
const HB_MAX_CONCURRENT_PINGS = 128;

// Orçamento de relógio de parede, contado desde a chegada do pedido. Fica abaixo do fastcgi_read_timeout
// do nginx (60s) e do CURLOPT_TIMEOUT do painel (90s): a resposta sai sempre, mesmo que incompleta,
// em vez de o nginx cortar a ligação e o PHP continuar rodando sozinho até o max_execution_time.
const HB_TOTAL_BUDGET_SEC = 40;
// Reserva garantida para a 2ª rodada (confirmação): 1s de pausa + escalonamento + -w + folga de kill.
const HB_ROUND2_RESERVE_SEC = 14;
// Folga depois do -w do próprio ping antes de o PHP matar um processo preso (nunca corta medição válida).
const HB_KILL_GRACE_SEC = 2;
// Escalona pings ao mesmo alvo vindos de várias origens, para não disparar rate-limit de ICMP no destino.
const HB_STAGGER_SEC = 0.2;
const HB_STAGGER_MAX_SEC = 3.0;
const HB_POLL_USEC = 100000;

// 1ª rodada: triagem rápida — 3 pacotes a cada 0,2s; quem responde a um já está online.
// -w = (count-1)*interval + wait, arredondado para cima e +1: o ping encerra sozinho antes do kill.
const HB_ROUND1 = ['count' => 3, 'interval' => '0.2', 'wait' => 2, 'deadline' => 4];
// 2ª rodada: confirmação — 5 pacotes a cada 1s e espera maior; só ela declara bloqueio.
const HB_ROUND2 = ['count' => 5, 'interval' => '1', 'wait' => 3, 'deadline' => 8];

header('Content-Type: application/json; charset=utf-8');

$secret = "81c94bf3fd20c1b97491fb72f5075c8e4b55af891bbfafd06810ac786884d577";

if (!isset($_SERVER['REQUEST_METHOD']) || $_SERVER['REQUEST_METHOD'] !== 'POST') {
    http_response_code(444);
    exit;
}

$rawBody = file_get_contents('php://input');
if (!is_string($rawBody) || $rawBody === '' || strlen($rawBody) > HB_MAX_BODY_BYTES) {
    http_response_code(444);
    exit;
}

$data = json_decode($rawBody, true);

// Autenticação obrigatória — qualquer falha retorna 444
if (!is_array($data) || !isset($data['secret']) || !is_string($data['secret']) || !hash_equals($secret, $data['secret'])) {
    http_response_code(444);
    exit;
}

if (!isset($data['ping_targets']) || !is_array($data['ping_targets']) || count($data['ping_targets']) > HB_MAX_TARGETS) {
    http_response_code(444);
    exit;
}

$ipServer = [];
foreach ($data['ping_targets'] as $key => $checkIp) {
    // json_decode converte chave "123" em int; sem normalizar, provedor com nome numérico derrubava a requisição toda.
    if (is_int($key)) {
        $key = (string) $key;
    }
    if (!is_string($key) || $key === '' || strlen($key) > 64) {
        http_response_code(444);
        exit;
    }
    if (!is_string($checkIp) || $checkIp === '' || !filter_var($checkIp, FILTER_VALIDATE_IP)) {
        http_response_code(444);
        exit;
    }
    $ipServer[$key] = $checkIp;
}
if ($ipServer === []) {
    http_response_code(444);
    exit;
}

// Só IP público atende cliente: origem privada/CGNAT falha o ping (ou sai via NAT) e viraria bloqueio inexistente.
function isPublicIpv4($addr)
{
    if (filter_var($addr, FILTER_VALIDATE_IP, FILTER_FLAG_IPV4 | FILTER_FLAG_NO_PRIV_RANGE | FILTER_FLAG_NO_RES_RANGE) === false) {
        return false;
    }

    // FILTER_FLAG_NO_RES_RANGE não cobre CGNAT (100.64.0.0/10).
    $parts = explode('.', $addr);
    $first = (int) $parts[0];
    $second = isset($parts[1]) ? (int) $parts[1] : 0;

    return !($first === 100 && $second >= 64 && $second <= 127);
}

// Lista IPv4 público de interfaces up. Equivale a `ip -4 -o addr show up scope global`,
// que entra como reserva se o PHP não enxergar as interfaces.
function listPublicIpv4()
{
    $found = [];
    // AF_INET só existe com ext/sockets; sem ela o nome virava string e nenhum IP era listado.
    $afInet = defined('AF_INET') ? AF_INET : 2;

    $ifaces = function_exists('net_get_interfaces') ? @net_get_interfaces() : false;
    if (is_array($ifaces)) {
        foreach ($ifaces as $info) {
            if (!is_array($info) || empty($info['up'])) {
                continue;
            }
            foreach ((isset($info['unicast']) ? $info['unicast'] : []) as $addrInfo) {
                if (!is_array($addrInfo) || !isset($addrInfo['family']) || (int) $addrInfo['family'] !== $afInet) {
                    continue;
                }
                $addr = trim((string) (isset($addrInfo['address']) ? $addrInfo['address'] : ''));
                if ($addr !== '' && isPublicIpv4($addr)) {
                    $found[$addr] = true;
                }
            }
        }
    }

    if ($found === []) {
        $raw = (string) @shell_exec('ip -4 -o addr show up scope global 2>/dev/null');
        if ($raw !== '' && preg_match_all('/\binet (\d{1,3}(?:\.\d{1,3}){3})\//', $raw, $m)) {
            foreach ($m[1] as $addr) {
                if (isPublicIpv4($addr)) {
                    $found[$addr] = true;
                }
            }
        }
    }

    return array_keys($found);
}

// Registro dos pings vivos: o shutdown mata o que sobrar, inclusive se o PHP morrer por limite de tempo.
$GLOBALS['hbRunning'] = [];
register_shutdown_function(static function () {
    foreach ($GLOBALS['hbRunning'] as $proc) {
        if (is_resource($proc)) {
            @proc_terminate($proc, 9);
            @proc_close($proc);
        }
    }
    $GLOBALS['hbRunning'] = [];
});

function hbPingBinary()
{
    static $ping = null;
    if ($ping === null) {
        $ping = 'ping';
        foreach (['/usr/bin/ping', '/bin/ping'] as $candidate) {
            if (is_executable($candidate)) {
                $ping = $candidate;
                break;
            }
        }
    }

    return $ping;
}

// Dispara um ping sem shell. stdin/stdout/stderr vão para /dev/null: só o código de saída interessa
// e nenhum pipe cheio pode travar o processo.
function hbSpawnPing(array $pair, array $round)
{
    $cmd = [
        hbPingBinary(), '-n', '-q',
        '-I', $pair['addr'],
        '-c', (string) $round['count'],
        '-i', (string) $round['interval'],
        '-W', (string) $round['wait'],
        '-w', (string) $round['deadline'],
        $pair['target'],
    ];
    $spec = [
        0 => ['file', '/dev/null', 'r'],
        1 => ['file', '/dev/null', 'w'],
        2 => ['file', '/dev/null', 'w'],
    ];
    $pipes = [];
    $proc = @proc_open($cmd, $spec, $pipes);
    if (!is_resource($proc)) {
        return null;
    }
    $GLOBALS['hbRunning'][(int) $proc] = $proc;

    return $proc;
}

function hbCloseProc($proc)
{
    unset($GLOBALS['hbRunning'][(int) $proc]);
    @proc_close($proc);
}

// Roda os pings em janela de concorrência até $hardStop (timestamp absoluto) e separa:
// failed = sem nenhuma resposta (bloqueio real); errors = não medido (ping não executou, foi morto
// ou não coube no orçamento); skipped = quantos ficaram sem medição por falta de tempo.
function runPingRound(array $pairs, array $round, $hardStop)
{
    $failed = [];
    $errors = [];
    $skipped = 0;
    if ($pairs === []) {
        return ['failed' => $failed, 'errors' => $errors, 'skipped' => $skipped];
    }

    // Cada ping precisa deste tempo inteiro antes do hardStop; senão nem dispara.
    $jobSpan = $round['deadline'] + HB_KILL_GRACE_SEC;

    $queue = [];
    $perTarget = [];
    $now = microtime(true);
    foreach (array_values($pairs) as $idx => $pair) {
        $slot = isset($perTarget[$pair['target']]) ? $perTarget[$pair['target']] : 0;
        $perTarget[$pair['target']] = $slot + 1;
        $queue[] = [
            'idx'        => $idx,
            'pair'       => $pair,
            'not_before' => $now + min($slot * HB_STAGGER_SEC, HB_STAGGER_MAX_SEC),
        ];
    }
    // usort não é estável no 7.4: desempata pelo índice original.
    usort($queue, static function (array $a, array $b) {
        if ($a['not_before'] == $b['not_before']) {
            return $a['idx'] - $b['idx'];
        }

        return $a['not_before'] < $b['not_before'] ? -1 : 1;
    });

    $running = [];

    while ($queue !== [] || $running !== []) {
        $now = microtime(true);
        if ($now >= $hardStop) {
            break;
        }

        while ($queue !== [] && count($running) < HB_MAX_CONCURRENT_PINGS && $queue[0]['not_before'] <= $now) {
            if ($now + $jobSpan > $hardStop) {
                // Não cabe mais nenhum ping completo: o resto da fila fica sem medição.
                break 2;
            }
            $item = array_shift($queue);
            $proc = hbSpawnPing($item['pair'], $round);
            if ($proc === null) {
                $errors[] = $item['pair'];
                continue;
            }
            $running[(int) $proc] = [
                'pair'      => $item['pair'],
                'proc'      => $proc,
                'kill_at'   => $now + $jobSpan,
                'term_sent' => false,
            ];
        }

        foreach ($running as $id => $job) {
            $status = proc_get_status($job['proc']);
            if ($status === false) {
                hbCloseProc($job['proc']);
                unset($running[$id]);
                $errors[] = $job['pair'];
                continue;
            }
            if ($status['running']) {
                if ($now >= $job['kill_at']) {
                    if (!$job['term_sent']) {
                        @proc_terminate($job['proc'], 15);
                        $running[$id]['term_sent'] = true;
                        $running[$id]['kill_at'] = $now + 1;
                    } else {
                        @proc_terminate($job['proc'], 9);
                    }
                }
                continue;
            }

            // exitcode só é válido nesta primeira leitura após o término: guardar antes do proc_close.
            hbCloseProc($job['proc']);
            unset($running[$id]);

            if (!empty($status['signaled'])) {
                $errors[] = $job['pair'];
                continue;
            }
            $rc = (int) $status['exitcode'];
            if ($rc === 0) {
                continue;
            }
            // 1 = nenhuma resposta (bloqueio real). 2+ = ping não executou (permissão, bind, alvo inválido).
            if ($rc === 1) {
                $failed[] = $job['pair'];
                continue;
            }
            $errors[] = $job['pair'];
        }

        if ($queue !== [] || $running !== []) {
            usleep(HB_POLL_USEC);
        }
    }

    // Orçamento estourado: par sem medição completa nunca pode virar bloqueio.
    foreach ($running as $job) {
        @proc_terminate($job['proc'], 9);
        hbCloseProc($job['proc']);
        $errors[] = $job['pair'];
        $skipped++;
    }
    foreach ($queue as $item) {
        $errors[] = $item['pair'];
        $skipped++;
    }

    return ['failed' => $failed, 'errors' => $errors, 'skipped' => $skipped];
}

// ---------- SSL ----------
// Certificado em disco, SAN por IP, e o que o nginx está de fato servindo em cada IP.
// Tudo aqui é aditivo na resposta: painel antigo ignora os campos novos.
const HB_NGINX_CONF_DIR = '/home/xui/bin/nginx/conf';
// Teto total dos handshakes locais (loopback, levam ms); o que não couber sai como null.
const HB_SSL_PROBE_BUDGET_SEC = 3.0;
const HB_SSL_PROBE_TIMEOUT_SEC = 1.0;
// O heartbeat roda a cada minuto: handshake que deu certo vale por este tempo, sem repetir.
// Resultado ruim nunca entra no cache (é retestado a cada pedido) e trocar o certificado invalida tudo.
const HB_SSL_PROBE_CACHE_SEC = 300;
const HB_SSL_PROBE_CACHE_FILE = '/home/xui/tmp/hb_ssl_probe.json';
// Abaixo disto o certificado sai como "expiring" (o de IP da Let's Encrypt dura cerca de 6 dias).
const HB_SSL_EXPIRING_SEC = 172800;
// Nginx e certificado não mudam a cada minuto. Uma hora, neste arquivo, sem depender do painel.
// Trocar o .conf ou o certificado muda o carimbo e invalida na hora — não espera a hora acabar.
const HB_STABLE_SEC = 3600;
const HB_STABLE_FILE = '/home/xui/tmp/hb_stable.json';

function hbNormalizeIp($ip)
{
    $bin = @inet_pton(trim((string) $ip));

    return $bin === false ? null : inet_ntop($bin);
}

// Portas de ports/*.conf: com "ssl" (ex.: [443]) ou sem (ex.: [80]).
function hbScanListenPorts($wantSsl)
{
    $ports = [];
    foreach ((array) @glob(HB_NGINX_CONF_DIR . '/ports/*.conf') as $file) {
        $raw = (string) @file_get_contents($file);
        if (!preg_match_all('/^\s*listen\s+([^;#]+);/mi', $raw, $m)) {
            continue;
        }
        foreach ($m[1] as $args) {
            if ((bool) preg_match('/\bssl\b/i', $args) !== (bool) $wantSsl) {
                continue;
            }
            $addr = preg_split('/\s+/', trim($args))[0];
            if (preg_match('/(?:^|:)(\d{1,5})$/', $addr, $pm)) {
                $ports[(int) $pm[1]] = true;
            }
        }
    }
    $ports = array_keys($ports);
    sort($ports);

    return $ports;
}

function hbSslCertPath()
{
    $raw = (string) @file_get_contents(HB_NGINX_CONF_DIR . '/ssl.conf');
    if (preg_match('/^\s*ssl_certificate\s+([^;\s]+)\s*;/mi', $raw, $m)) {
        return $m[1][0] === '/' ? $m[1] : HB_NGINX_CONF_DIR . '/' . $m[1];
    }

    return HB_NGINX_CONF_DIR . '/server.crt';
}

function hbDnField(array $dn, $field)
{
    if (!isset($dn[$field])) {
        return '';
    }

    return is_array($dn[$field]) ? implode(' ', $dn[$field]) : (string) $dn[$field];
}

// Lê o certificado folha do arquivo que o nginx usa. null = sem openssl ou sem certificado legível.
function hbScanCertFile()
{
    if (!function_exists('openssl_x509_parse')) {
        return null;
    }
    $pem = @file_get_contents(hbSslCertPath());
    if (!is_string($pem) || $pem === '') {
        return null;
    }
    $x509 = @openssl_x509_read($pem); // primeiro bloco do fullchain = folha
    $info = $x509 ? @openssl_x509_parse($x509) : false;
    if (!is_array($info)) {
        return null;
    }

    $sanIps = [];
    $sanDns = [];
    $san = isset($info['extensions']['subjectAltName']) ? (string) $info['extensions']['subjectAltName'] : '';
    foreach (explode(',', $san) as $entry) {
        $entry = trim($entry);
        if (stripos($entry, 'IP Address:') === 0) {
            $ip = hbNormalizeIp(substr($entry, 11));
            if ($ip !== null) {
                $sanIps[$ip] = true;
            }
        } elseif (stripos($entry, 'DNS:') === 0) {
            $sanDns[] = strtolower(substr($entry, 4));
        }
    }

    $issuer  = isset($info['issuer']) && is_array($info['issuer']) ? $info['issuer'] : [];
    $subject = isset($info['subject']) && is_array($info['subject']) ? $info['subject'] : [];

    return [
        'fingerprint' => strtolower((string) @openssl_x509_fingerprint($x509, 'sha256')),
        'not_before'  => isset($info['validFrom_time_t']) ? (int) $info['validFrom_time_t'] : 0,
        'not_after'   => isset($info['validTo_time_t']) ? (int) $info['validTo_time_t'] : 0,
        'issuer'      => trim(hbDnField($issuer, 'O') . ' ' . hbDnField($issuer, 'CN')),
        'self_signed' => $issuer == $subject,
        'san_ips'     => array_keys($sanIps),
        'san_dns'     => $sanDns,
    ];
}

// Handshake TLS local em $ip:$port. Devolve o sha256 do certificado servido; false = a porta recusou ou
// o TLS falhou na hora; null = estourou o tempo (servidor sobrecarregado), que não prova nada sobre o SSL.
function hbProbeServedCert($ip, $port)
{
    $ctx = stream_context_create(['ssl' => [
        'capture_peer_cert' => true,
        'verify_peer'       => false,
        'verify_peer_name'  => false,
        'SNI_enabled'       => false,
    ]]);
    $host   = strpos($ip, ':') !== false ? '[' . $ip . ']' : $ip;
    $errno  = 0;
    $errstr = '';
    $t0 = microtime(true);
    $fp = @stream_socket_client('ssl://' . $host . ':' . $port, $errno, $errstr, HB_SSL_PROBE_TIMEOUT_SEC, STREAM_CLIENT_CONNECT, $ctx);
    if (!is_resource($fp)) {
        // 110 = ETIMEDOUT; o handshake lento não devolve errno, então o relógio decide.
        $timedOut = $errno === 110 || (microtime(true) - $t0) >= HB_SSL_PROBE_TIMEOUT_SEC * 0.9;

        return $timedOut ? null : false;
    }
    $params = stream_context_get_params($fp);
    @fclose($fp);
    if (!isset($params['options']['ssl']['peer_certificate'])) {
        return false;
    }

    return strtolower((string) @openssl_x509_fingerprint($params['options']['ssl']['peer_certificate'], 'sha256'));
}

// Cache dos handshakes bons: [ip => timestamp], válido só para o mesmo certificado e a mesma porta.
function hbSslProbeCacheLoad($fingerprint, $port)
{
    $raw  = @file_get_contents(HB_SSL_PROBE_CACHE_FILE);
    $data = is_string($raw) ? json_decode($raw, true) : null;
    if (!is_array($data) || !isset($data['fp'], $data['port'], $data['ok']) || !is_array($data['ok'])
        || $data['fp'] !== $fingerprint || (int) $data['port'] !== (int) $port) {
        return [];
    }

    return $data['ok'];
}

function hbSslProbeCacheSave($fingerprint, $port, array $ok)
{
    $tmp = HB_SSL_PROBE_CACHE_FILE . '.' . getmypid();
    if (@file_put_contents($tmp, json_encode(['fp' => $fingerprint, 'port' => $port, 'ok' => $ok])) === false) {
        return;
    }
    if (!@rename($tmp, HB_SSL_PROBE_CACHE_FILE)) {
        @unlink($tmp);
    }
}

// Monta o bloco "ssl" da resposta e o estado por IP.
// ssl_status: ok | no_listener | no_cert | not_in_cert | self_signed | not_yet_valid | expired
//             | not_serving (a porta SSL não respondeu TLS neste IP) | stale_cert (nginx serve outro
//             certificado que o do arquivo: faltou reload depois da renovação).
function hbCollectSsl(array $addrs)
{
    $now   = time();
    $ports = hbListenPorts(true);
    $cert  = hbReadCertFile();

    $global = null;
    if ($ports === []) {
        $global = 'no_listener';
    } elseif ($cert === null) {
        $global = 'no_cert';
    } elseif ($cert['self_signed']) {
        $global = 'self_signed';
    } elseif ($now < $cert['not_before']) {
        $global = 'not_yet_valid';
    } elseif ($now >= $cert['not_after']) {
        $global = 'expired';
    }

    $covered  = $cert !== null ? array_flip($cert['san_ips']) : [];
    $port     = $ports !== [] ? (in_array(443, $ports, true) ? 443 : $ports[0]) : null;
    $canProbe = $port !== null && $cert !== null && function_exists('stream_socket_client');
    $cache    = $canProbe ? hbSslProbeCacheLoad($cert['fingerprint'], $port) : [];
    $newCache = [];
    $probeEnd = microtime(true) + HB_SSL_PROBE_BUDGET_SEC;

    $perIp = [];
    foreach ($addrs as $addr) {
        $inCert  = isset($covered[hbNormalizeIp($addr)]);
        $serving = null; // null = não testado
        $status  = $global !== null ? $global : ($inCert ? 'ok' : 'not_in_cert');

        if ($canProbe) {
            if (isset($cache[$addr]) && $now - (int) $cache[$addr] < HB_SSL_PROBE_CACHE_SEC && $now >= (int) $cache[$addr]) {
                $serving = true;
                $newCache[$addr] = (int) $cache[$addr];
            } elseif (microtime(true) < $probeEnd) {
                $served = hbProbeServedCert($addr, $port);
                if ($served === null) {
                    // Timeout: fica como não testado; o ssl segue o que o certificado diz.
                    $serving = null;
                } elseif ($served === false) {
                    $serving = false;
                    if ($status === 'ok') {
                        $status = 'not_serving';
                    }
                } elseif ($served !== $cert['fingerprint']) {
                    $serving = true;
                    if ($status === 'ok') {
                        $status = 'stale_cert';
                    }
                } else {
                    $serving = true;
                    $newCache[$addr] = $now;
                }
            }
        }

        $perIp[$addr] = [
            'ssl'         => $status === 'ok',
            'ssl_status'  => $status,
            'ssl_in_cert' => $inCert,
            'ssl_serving' => $serving,
        ];
    }

    if ($canProbe && $newCache != $cache) {
        hbSslProbeCacheSave($cert['fingerprint'], $port, $newCache);
    }

    $summary = [
        'enabled' => $ports !== [],
        'ports'   => $ports,
        'cert'    => null,
    ];
    if ($cert !== null) {
        $left = $cert['not_after'] - $now;
        $summary['cert'] = [
            'issuer'      => $cert['issuer'],
            'self_signed' => $cert['self_signed'],
            'expires_in'  => $left,
            'valid'       => $now >= $cert['not_before'] && $left > 0,
            'expiring'    => $left > 0 && $left < HB_SSL_EXPIRING_SEC,
        ];
    }

    return ['summary' => $summary, 'per_ip' => $perIp];
}

// ---------- IPv6 ----------
// Só leitura de /proc: endereços globais públicos, rota padrão e se o nginx escuta em IPv6.
// Não entra em "ips" (lá é resultado de ping IPv4 por provedor); sai num bloco "ipv6" separado.
function listPublicIpv6()
{
    $found = [];
    foreach ((array) @file('/proc/net/if_inet6', FILE_IGNORE_NEW_LINES) as $line) {
        // endereço(32 hex) índice prefixo escopo flags interface — escopo 00 = global.
        $cols = preg_split('/\s+/', trim((string) $line));
        if (count($cols) < 6 || $cols[3] !== '00' || !preg_match('/^[0-9a-f]{32}$/i', $cols[0])) {
            continue;
        }
        $addr = @inet_ntop((string) hex2bin($cols[0]));
        if (!is_string($addr)) {
            continue;
        }
        // Fora ULA (fc00::/7) e faixas reservadas: só o que atende cliente pela internet.
        if (filter_var($addr, FILTER_VALIDATE_IP, FILTER_FLAG_IPV6 | FILTER_FLAG_NO_PRIV_RANGE | FILTER_FLAG_NO_RES_RANGE) === false) {
            continue;
        }
        $found[$addr] = @inet_pton($addr);
    }
    asort($found, SORT_STRING); // ordem numérica do endereço

    return array_keys($found);
}

function hbIpv6HasDefaultRoute()
{
    foreach ((array) @file('/proc/net/ipv6_route', FILE_IGNORE_NEW_LINES) as $line) {
        $cols = preg_split('/\s+/', trim((string) $line));
        // destino ::/0 numa interface real (a entrada em "lo" é a rota de descarte do kernel).
        if (count($cols) >= 10 && $cols[1] === '00' && trim($cols[0], '0') === '' && $cols[9] !== 'lo') {
            return true;
        }
    }

    return false;
}

function hbScanNginxIpv6()
{
    foreach ((array) @glob(HB_NGINX_CONF_DIR . '/ports/*.conf') as $file) {
        if (preg_match('/^\s*listen\s+\[/mi', (string) @file_get_contents($file))) {
            return true;
        }
    }

    return false;
}

// $sslPerIp = estado de SSL por endereço já calculado por hbCollectSsl (mesmos campos de "ips").
function hbCollectIpv6(array $addrs, array $sslPerIp)
{
    $withSsl = 0;
    foreach ($addrs as $addr) {
        $withSsl += !empty($sslPerIp[$addr]['ssl']) ? 1 : 0;
    }
    $route = hbIpv6HasDefaultRoute();

    return [
        // enabled = tem endereço público E rota de saída; só endereço sem rota não atende ninguém.
        'enabled'       => $addrs !== [] && $route,
        'count'         => count($addrs),
        'ssl_count'     => $withSsl,
        'default_route' => $route,
        'nginx_listen'  => hbNginxListensIpv6(),
    ];
}

// ---------- QUIC / HTTP/3 ----------
// Portas com "listen ... quic" na configuração ativa do nginx. O listen de QUIC fica em custom.conf
// (o XUI regenera ports/*.conf), então olha os .conf da raiz e de ports/; linha comentada não conta.
function hbScanQuicPorts()
{
    $ports = [];
    $files = array_merge((array) @glob(HB_NGINX_CONF_DIR . '/*.conf'), (array) @glob(HB_NGINX_CONF_DIR . '/ports/*.conf'));
    foreach ($files as $file) {
        $raw = (string) @file_get_contents($file);
        if (!preg_match_all('/^\s*listen\s+([^;#]+);/mi', $raw, $m)) {
            continue;
        }
        foreach ($m[1] as $args) {
            if (!preg_match('/\bquic\b/i', $args)) {
                continue;
            }
            $addr = preg_split('/\s+/', trim($args))[0];
            if (preg_match('/(?:^|:)(\d{1,5})$/', $addr, $pm)) {
                $ports[(int) $pm[1]] = true;
            }
        }
    }
    $ports = array_keys($ports);
    sort($ports);

    return $ports;
}

// Tem socket UDP aberto nesta porta (IPv4 ou IPv6)? Só leitura de /proc/net/udp*.
function hbUdpPortBound($port)
{
    foreach (['/proc/net/udp', '/proc/net/udp6'] as $file) {
        foreach ((array) @file($file, FILE_IGNORE_NEW_LINES) as $line) {
            // "  sl  local_address rem_address ..." — local_address = IPHEX:PORTAHEX
            if (preg_match('/^\s*\d+:\s+[0-9A-F]+:([0-9A-F]{4})\s/i', (string) $line, $m) && hexdec($m[1]) === (int) $port) {
                return true;
            }
        }
    }

    return false;
}

// O padrão do servidor é HTTP/2 no SSL: "http2 on;" ou o parâmetro antigo "listen ... http2".
function hbScanNginxHttp2()
{
    $files = array_merge((array) @glob(HB_NGINX_CONF_DIR . '/*.conf'), (array) @glob(HB_NGINX_CONF_DIR . '/ports/*.conf'));
    foreach ($files as $file) {
        $raw = (string) @file_get_contents($file);
        if (preg_match('/^\s*http2\s+on\s*;/mi', $raw) || preg_match('/^\s*listen\s+[^;#]*\bhttp2\b[^;#]*;/mi', $raw)) {
            return true;
        }
    }

    return false;
}

function hbScanAltSvc()
{
    foreach ((array) @glob(HB_NGINX_CONF_DIR . '/*.conf') as $file) {
        if (preg_match('/^\s*add_header\s+Alt-Svc\s+[^;]*\bh3\b/mi', (string) @file_get_contents($file))) {
            return true;
        }
    }

    return false;
}

function hbScanUdpBound(array $ports)
{
    $listening = [];
    foreach ($ports as $port) {
        if (hbUdpPortBound($port)) {
            $listening[] = (int) $port;
        }
    }
    sort($listening);

    return $listening;
}

// QUIC NÃO deve ficar ligado (o padrão é HTTP/2 no SSL): este bloco existe para o painel avisar e alguém desativar.
// enabled = o nginx está de fato escutando em UDP: nas portas com "listen ... quic" ou nas portas SSL
//           (pega também o QUIC que saiu da configuração mas continua no ar por falta de reload).
// configured = ainda há "listen ... quic" na configuração. alert = qualquer um dos dois: tem o que desativar.
// Portas, Alt-Svc e UDP vêm do cache de uma hora (hbStableFacts). $supported = binário com HTTP/3, ou null.
function hbCollectQuic($supported)
{
    $facts     = hbStableFacts();
    $ports     = $facts['quic_ports'];
    $listening = $facts['udp_ports'];
    $altSvc    = !empty($facts['alt_svc']);

    return [
        'enabled'         => $listening !== [],
        'configured'      => $ports !== [],
        'alert'           => $listening !== [] || $ports !== [] || $altSvc,
        'supported'       => $supported,
        'ports'           => $ports,
        'listening_ports' => $listening,
        'alt_svc'         => $altSvc,
    ];
}

// ---------- Saúde do servidor ----------
// Roda várias vezes por minuto, então nada aqui abre processo: só leitura de /proc e /sys, um statfs por disco
// e um GET local no stub_status. Taxas (CPU, banda, retransmissão, req/s) saem da diferença entre os
// contadores desta chamada e os da anterior, guardados em HB_STATE_FILE — sem sleep para medir.
const HB_STATE_FILE = '/home/xui/tmp/hb_state.json';
// Janela aceita entre duas amostras; fora dela as taxas saem null (1ª chamada, reboot, painel parado).
// O painel manda os provedores em lotes: várias chamadas seguidas na mesma rodada. A coleta roda no
// máximo uma vez neste intervalo; as outras chamadas devolvem o mesmo bloco pronto (um arquivo lido),
// então todo lote recebe números iguais e as taxas nunca são medidas em janela de poucos segundos.
const HB_SYSTEM_MIN_INTERVAL_SEC = 30.0;
const HB_RATE_MIN_SEC = 1.0;
const HB_RATE_MAX_SEC = 900.0;

function hbStateLoad()
{
    $raw  = @file_get_contents(HB_STATE_FILE);
    $data = is_string($raw) ? json_decode($raw, true) : null;

    return is_array($data) ? $data : [];
}

function hbStateSave(array $state)
{
    $tmp = HB_STATE_FILE . '.' . getmypid();
    if (@file_put_contents($tmp, json_encode($state)) === false) {
        return;
    }
    if (!@rename($tmp, HB_STATE_FILE)) {
        @unlink($tmp);
    }
}

function hbDiskUsage($path)
{
    $total = @disk_total_space($path);
    $free  = @disk_free_space($path);
    if (!($total > 0) || $free === false) {
        return null;
    }

    return [
        'total_gb' => round($total / 1073741824, 1),
        'free_gb'  => round($free / 1073741824, 1),
        'used_pct' => round(100 - ($free / $total) * 100, 1),
    ];
}

// Interface da rota padrão (ex.: bond0).
function hbDefaultIface()
{
    foreach ((array) @file('/proc/net/route', FILE_IGNORE_NEW_LINES) as $line) {
        $cols = preg_split('/\s+/', trim((string) $line));
        if (count($cols) >= 8 && $cols[1] === '00000000' && $cols[7] === '00000000'
            && preg_match('/^[A-Za-z0-9_.:-]+$/', $cols[0])) {
            return $cols[0];
        }
    }

    return null;
}

// Estado do bond: placa caída deixa o servidor no ar com metade da banda, sem ninguém perceber.
function hbBondInfo($iface)
{
    $raw = @file_get_contents('/proc/net/bonding/' . $iface);
    if (!is_string($raw) || $raw === '') {
        return null;
    }
    $slaves = [];
    $chunks = explode('Slave Interface: ', $raw);
    array_shift($chunks);
    foreach ($chunks as $chunk) {
        $slaves[] = [
            'name'       => trim((string) strtok($chunk, "\n")),
            'up'         => (bool) preg_match('/^MII Status:\s*up\s*$/mi', $chunk),
            'speed_mbps' => preg_match('/^Speed:\s*(\d+)/mi', $chunk, $m) ? (int) $m[1] : null,
        ];
    }
    $down = [];
    $anyDown = false;
    foreach ($slaves as $slave) {
        if ($slave['up']) {
            continue;
        }
        $anyDown = true;
        if ($slave['name'] !== '') {
            $down[] = $slave['name'];
        }
    }

    return ['degraded' => $anyDown || $slaves === [], 'down' => $down];
}

// RAID por software. degraded = disco faltando ([U_]) ou array inativo.
function hbRaidInfo()
{
    $lines = @file('/proc/mdstat', FILE_IGNORE_NEW_LINES);
    if (!is_array($lines)) {
        return [];
    }
    $arrays = [];
    foreach ($lines as $i => $line) {
        if (!preg_match('/^(md\S*)\s*:\s*(\S+)(?:\s+\([^)]*\))?\s+(\S+)/', $line, $m)) {
            continue;
        }
        $next = isset($lines[$i + 1]) ? $lines[$i + 1] : '';
        $missing = preg_match('/\[([U_]+)\]\s*$/', $next, $u) && strpos($u[1], '_') !== false;
        $arrays[] = [
            'name'     => $m[1],
            'level'    => $m[3],
            'state'    => $m[2],
            'degraded' => $missing || $m[2] !== 'active',
        ];
    }

    return $arrays;
}

function hbCpuTempC()
{
    foreach ((array) @glob('/sys/class/hwmon/hwmon*/name') as $nameFile) {
        $name = trim((string) @file_get_contents($nameFile));
        if ($name !== 'k10temp' && $name !== 'coretemp' && $name !== 'zenpower') {
            continue;
        }
        $raw = @file_get_contents(dirname($nameFile) . '/temp1_input');
        if (is_string($raw) && is_numeric(trim($raw))) {
            return round(((int) $raw) / 1000, 1);
        }
    }

    return null;
}

// stub_status do nginx pela porta HTTP local (location /nginx_status só aceita 127.0.0.1).
function hbNginxStatus()
{
    $ports = hbListenPorts(false);
    if ($ports === []) {
        return null;
    }
    $port   = in_array(80, $ports, true) ? 80 : $ports[0];
    $errno  = 0;
    $errstr = '';
    // Local responde em menos de 1 ms; se passar de 0,3 s o nginx está saturado e o campo sai vazio.
    $fp = @stream_socket_client('tcp://127.0.0.1:' . $port, $errno, $errstr, 0.3);
    if (!is_resource($fp)) {
        return null;
    }
    stream_set_timeout($fp, 0, 300000);
    @fwrite($fp, "GET /nginx_status HTTP/1.0\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
    $raw = (string) @stream_get_contents($fp, 4096);
    @fclose($fp);
    if (!preg_match('/Active connections:\s*(\d+)/', $raw, $a)
        || !preg_match('/\n\s*(\d+)\s+(\d+)\s+(\d+)\s*\n/', $raw, $c)
        || !preg_match('/Reading:\s*(\d+)\s+Writing:\s*(\d+)\s+Waiting:\s*(\d+)/', $raw, $r)) {
        return null;
    }

    return [
        'active'   => (int) $a[1],
        'requests' => (int) $c[3],
    ];
}

// Conta processos por nome lendo /proc/<pid>/comm (ffmpeg = streams/transcodes rodando agora).
// $ffmpegPids recebe o PID de cada ffmpeg vivo, para hbFfmpegInfo ver qual binário cada um executa.
function hbProcCounts(array &$ffmpegPids = null)
{
    $ffmpegPids = [];
    $counts = ['ffmpeg' => 0, 'nginx' => 0];
    $dir = @opendir('/proc');
    if (!is_resource($dir)) {
        return null;
    }
    while (($entry = readdir($dir)) !== false) {
        if (!ctype_digit($entry)) {
            continue;
        }
        $comm = @file_get_contents('/proc/' . $entry . '/comm');
        if (!is_string($comm)) {
            continue;
        }
        $comm = trim($comm);
        if ($comm === 'ffmpeg') {
            $counts['ffmpeg']++;
            $ffmpegPids[] = (int) $entry;
        } elseif ($comm === 'nginx') {
            $counts['nginx']++;
        }
    }
    closedir($dir);

    return $counts;
}

// ---------- ffmpeg ----------
// Versão do ffmpeg que está RODANDO agora, lida do binário que cada processo de fato executa
// (/proc/<pid>/exe), e não do arquivo da pasta: canal que subiu antes de uma troca de binário continua
// na versão antiga até reiniciar, e é essa que sai aqui. O XUI tem uma pasta por opção do painel
// (4.0, 4.3, 4.4) e o conteúdo pode não ser o que o nome diz, por isso a versão vem de "ffmpeg -version".
// Cada binário diferente só é executado uma vez; depois a versão sai do estado guardado.
// version  = versão usada pela maioria dos ffmpeg rodando agora (null sem nenhum canal em ffmpeg).
// folder   = pasta dessa maioria.
// running  = um item por binário em execução: pasta, versão, quantos processos e outdated (true = o
//            arquivo da pasta já foi trocado; esses processos só mudam de versão quando reiniciarem).
// outdated = total de processos nessa situação.
// versions = versão do arquivo que está em cada pasta agora; null = o binário não executa neste sistema.
const HB_FFMPEG_DIR = '/home/xui/bin/ffmpeg_bin';

// Identidade de um binário: mesmo arquivo = mesmo carimbo, pelo caminho da pasta ou por /proc/<pid>/exe.
function hbFileSig($path)
{
    $st = @stat($path);
    if (!is_array($st)) {
        return null;
    }

    return $st['dev'] . ':' . $st['ino'] . ':' . $st['size'] . ':' . $st['mtime'];
}

function hbFfmpegVersionOf($path)
{
    // timeout: binário que trava não segura o heartbeat; o que dá segfault sai vazio (null).
    $raw = (string) @shell_exec('timeout 3 ' . escapeshellarg($path) . ' -version 2>/dev/null');

    return preg_match('/^ffmpeg version (\S{1,64})/', $raw, $m) ? $m[1] : null;
}

function hbFfmpegInfo(array $prev, array &$next, array $ffmpegPids)
{
    // [carimbo => versão|null] de tudo que já foi executado para ler a versão.
    $cache = isset($prev['ffmpeg_ver']) && is_array($prev['ffmpeg_ver']) ? $prev['ffmpeg_ver'] : [];
    $known = [];
    $lookup = static function ($sig, $path) use ($cache, &$known) {
        if (array_key_exists($sig, $known)) {
            return $known[$sig];
        }
        if (array_key_exists($sig, $cache) && ($cache[$sig] === null || is_string($cache[$sig]))) {
            return $known[$sig] = $cache[$sig];
        }

        return $known[$sig] = hbFfmpegVersionOf($path);
    };

    $versions = [];
    foreach ((array) @glob(HB_FFMPEG_DIR . '/*/ffmpeg') as $bin) {
        $folder = basename(dirname($bin));
        $sig = hbFileSig($bin);
        if ($sig === null || !preg_match('/^[A-Za-z0-9._-]{1,16}$/', $folder)) {
            continue;
        }
        $versions[(string) $folder] = $lookup($sig, $bin);
    }

    $groups = [];
    $outdated = 0;
    $prefix = HB_FFMPEG_DIR . '/';
    foreach ($ffmpegPids as $pid) {
        $link = '/proc/' . (int) $pid . '/exe';
        $exe  = @readlink($link);
        $sig  = hbFileSig($link);
        if (!is_string($exe) || $sig === null) {
            continue; // processo terminou entre a contagem e a leitura
        }
        // O kernel acrescenta " (deleted)" quando o arquivo em execução já foi substituído.
        $stale = substr($exe, -10) === ' (deleted)';
        if ($stale) {
            $exe = substr($exe, 0, -10);
        }
        if (strpos($exe, $prefix) !== 0) {
            continue;
        }
        if (!isset($groups[$sig])) {
            $groups[$sig] = [
                'folder'   => basename(dirname($exe)),
                // /proc/<pid>/exe executa o binário do processo mesmo depois de apagado do disco.
                'version'  => $lookup($sig, $link),
                'count'    => 0,
                'outdated' => $stale,
            ];
        }
        $groups[$sig]['count']++;
        $outdated += $stale ? 1 : 0;
    }
    $next['ffmpeg_ver'] = $known;

    $running = array_values($groups);
    usort($running, static function (array $a, array $b) {
        return $b['count'] - $a['count'];
    });
    // Maioria por versão: dois binários da mesma versão somam.
    $byVersion = [];
    foreach ($running as $group) {
        if ($group['version'] !== null) {
            $byVersion[$group['version']] = (isset($byVersion[$group['version']]) ? $byVersion[$group['version']] : 0) + $group['count'];
        }
    }
    arsort($byVersion);
    $version = $byVersion !== [] ? (string) array_key_first($byVersion) : null;
    $folder = null;
    foreach ($running as $group) {
        if ($group['version'] === $version) {
            $folder = $group['folder'];
            break;
        }
    }

    return [
        'version'  => $version,
        'folder'   => $folder,
        'running'  => $running,
        'outdated' => $outdated,
        'versions' => (object) $versions,
    ];
}

// A versão do nginx só muda quando o binário muda: guarda no estado em vez de rodar "nginx -v" todo minuto.
function hbNginxVersion(array $prev, array &$next)
{
    $bin = '/home/xui/bin/nginx/sbin/nginx';
    if (!is_executable($bin)) {
        return null;
    }
    $sig = @filemtime($bin) . ':' . @filesize($bin);
    if (isset($prev['nginx_sig'], $prev['nginx_ver'], $prev['nginx_h3']) && $prev['nginx_sig'] === $sig && is_string($prev['nginx_ver'])) {
        $next['nginx_sig'] = $sig;
        $next['nginx_ver'] = $prev['nginx_ver'];
        $next['nginx_h3']  = (bool) $prev['nginx_h3'];

        return $prev['nginx_ver'];
    }
    // -V traz a versão e os módulos compilados: nginx_h3 = binário tem --with-http_v3_module.
    $raw = trim((string) @shell_exec($bin . ' -V 2>&1'));
    if ($raw !== '' && preg_match('/nginx\/([\d.]+)/', $raw, $m)) {
        $next['nginx_sig'] = $sig;
        $next['nginx_ver'] = $m[1];
        $next['nginx_h3']  = strpos($raw, '--with-http_v3_module') !== false;

        return $m[1];
    }

    return null;
}

// $prev = amostra da chamada anterior; $next recebe os contadores desta (quem chama grava).
function hbCollectSystem(array $prev, array &$next)
{
    $dt = isset($prev['t']) && is_numeric($prev['t']) ? $next['t'] - (float) $prev['t'] : 0.0;
    if ($dt < HB_RATE_MIN_SEC || $dt > HB_RATE_MAX_SEC) {
        $dt = null;
    }
    // Diferença de um contador desde a amostra anterior; null se não há amostra ou o contador zerou (reboot).
    $delta = static function ($key) use ($prev, &$next, $dt) {
        if ($dt === null || !isset($prev[$key], $next[$key]) || !is_numeric($prev[$key])) {
            return null;
        }
        $d = $next[$key] - $prev[$key];

        return $d < 0 ? null : $d;
    };

    $sys = [
        'php_version' => PHP_VERSION,
        'kernel'      => php_uname('r'),
    ];
    $osRelease = (string) @file_get_contents('/etc/os-release');
    if (preg_match('/^PRETTY_NAME="?([^"\n]+)"?/m', $osRelease, $m)) {
        $sys['os'] = $m[1];
    }
    $sys['reboot_required'] = file_exists('/var/run/reboot-required');

    $load = function_exists('sys_getloadavg') ? @sys_getloadavg() : false;
    if (is_array($load) && count($load) >= 3) {
        $sys['load'] = [round($load[0], 2), round($load[1], 2), round($load[2], 2)];
    }
    $cpuinfo = (string) @file_get_contents('/proc/cpuinfo');
    $cpus = $cpuinfo !== '' ? (int) preg_match_all('/^processor\s*:/m', $cpuinfo) : 0;
    if ($cpus > 0) {
        $sys['cpus'] = $cpus;
    }
    $uptime = (string) @file_get_contents('/proc/uptime');
    if ($uptime !== '') {
        $sys['uptime_sec'] = (int) $uptime;
    }

    // CPU: uso real no intervalo (load sozinho engana em máquina com muitos núcleos).
    $stat = (string) @file_get_contents('/proc/stat', false, null, 0, 512);
    if (preg_match('/^cpu\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)/', $stat, $c)) {
        $next['cpu_total']  = (int) $c[1] + (int) $c[2] + (int) $c[3] + (int) $c[4] + (int) $c[5] + (int) $c[6] + (int) $c[7] + (int) $c[8];
        $next['cpu_idle']   = (int) $c[4];
        $next['cpu_iowait'] = (int) $c[5];
        $next['cpu_steal']  = (int) $c[8];
        $cpu = ['usage_pct' => null, 'iowait_pct' => null, 'steal_pct' => null];
        $dTotal = $delta('cpu_total');
        if ($dTotal !== null && $dTotal > 0) {
            $dIdle = $delta('cpu_idle');
            $dIo   = $delta('cpu_iowait');
            $dSt   = $delta('cpu_steal');
            if ($dIdle !== null && $dIo !== null && $dSt !== null) {
                $cpu['usage_pct']  = round(max(0, 100 - ($dIdle + $dIo) * 100 / $dTotal), 1);
                $cpu['iowait_pct'] = round($dIo * 100 / $dTotal, 1);
                $cpu['steal_pct']  = round($dSt * 100 / $dTotal, 1);
            }
        }
        $temp = hbCpuTempC();
        if ($temp !== null) {
            $cpu['temp_c'] = $temp;
        }
        $sys['cpu'] = $cpu;
    }

    $mem = (string) @file_get_contents('/proc/meminfo');
    if (preg_match('/^MemTotal:\s+(\d+)/m', $mem, $t) && preg_match('/^MemAvailable:\s+(\d+)/m', $mem, $a)) {
        $sys['mem_total_mb'] = (int) round($t[1] / 1024);
        $sys['mem_used_pct'] = $t[1] > 0 ? round(100 - $a[1] * 100 / $t[1], 1) : null;
    }
    if (preg_match('/^SwapTotal:\s+(\d+)/m', $mem, $st) && preg_match('/^SwapFree:\s+(\d+)/m', $mem, $sf) && (int) $st[1] > 0) {
        $sys['swap_total_mb'] = (int) round($st[1] / 1024);
        $sys['swap_used_mb'] = (int) round(($st[1] - $sf[1]) / 1024);
    }
    // Processo morto por falta de memória: total desde o boot e quantos desde a chamada anterior.
    $vmstat = (string) @file_get_contents('/proc/vmstat');
    if (preg_match('/^oom_kill\s+(\d+)/m', $vmstat, $o)) {
        $next['oom'] = (int) $o[1];
        $sys['oom_kills'] = (int) $o[1];
        $sys['oom_kills_new'] = $delta('oom');
    }

    $root = hbDiskUsage('/home/xui');
    if ($root !== null) {
        $sys['disk_free_gb']  = $root['free_gb'];
        $sys['disk_used_pct'] = $root['used_pct'];
    }
    // tmpfs dos streams cheio = canais param de gravar segmento; o de tmp cheio trava o XUI.
    $storage = [];
    foreach (['streams' => '/home/xui/content/streams', 'tmp' => '/home/xui/tmp'] as $label => $path) {
        $usage = is_dir($path) ? hbDiskUsage($path) : null;
        if ($usage !== null) {
            $storage[$label] = ['used_pct' => $usage['used_pct']];
        }
    }
    if ($storage !== []) {
        $sys['storage'] = $storage;
    }
    $raid = [];
    foreach (hbRaidInfo() as $array) {
        if (!empty($array['degraded']) && $array['name'] !== '') {
            $raid[] = ['name' => $array['name'], 'degraded' => true];
        }
    }
    if ($raid !== []) {
        $sys['raid'] = $raid;
    }

    // Rede: banda real da interface de saída no intervalo.
    $iface = hbDefaultIface();
    if ($iface !== null) {
        $net = ['iface' => $iface, 'speed_mbps' => null, 'rx_mbps' => null, 'tx_mbps' => null, 'tx_used_pct' => null, 'rx_drop_new' => null, 'errors_new' => null];
        $speed = trim((string) @file_get_contents('/sys/class/net/' . $iface . '/speed'));
        if (is_numeric($speed) && (int) $speed > 0) {
            $net['speed_mbps'] = (int) $speed;
        }
        $dev = (string) @file_get_contents('/proc/net/dev');
        if (preg_match('/^\s*' . preg_quote($iface, '/') . ':\s*(.+)$/m', $dev, $m)) {
            $cols = preg_split('/\s+/', trim($m[1]));
            if (count($cols) >= 12) {
                $next['net_if']   = $iface;
                $next['net_rx']   = (int) $cols[0];
                $next['net_tx']   = (int) $cols[8];
                $next['net_drop'] = (int) $cols[3];
                $next['net_errs'] = (int) $cols[2] + (int) $cols[10];
                if (isset($prev['net_if']) && $prev['net_if'] === $iface) {
                    $dRx = $delta('net_rx');
                    $dTx = $delta('net_tx');
                    if ($dRx !== null && $dTx !== null) {
                        $net['rx_mbps'] = round($dRx * 8 / $dt / 1000000, 1);
                        $net['tx_mbps'] = round($dTx * 8 / $dt / 1000000, 1);
                        if ($net['speed_mbps'] !== null) {
                            $net['tx_used_pct'] = round($net['tx_mbps'] * 100 / $net['speed_mbps'], 1);
                        }
                    }
                    $net['rx_drop_new'] = $delta('net_drop');
                    $net['errors_new']  = $delta('net_errs');
                }
            }
        }
        $bond = hbBondInfo($iface);
        if ($bond !== null) {
            $net['bond'] = $bond;
        }
        $sys['net'] = $net;
    }

    // TCP: retransmissão alta = cliente travando mesmo com o servidor "online".
    $snmp = (string) @file_get_contents('/proc/net/snmp');
    if (preg_match('/^Tcp:\s+(\D.*)\nTcp:\s+(.*)$/m', $snmp, $m)) {
        $names = preg_split('/\s+/', trim($m[1]));
        $vals  = preg_split('/\s+/', trim($m[2]));
        if (count($names) === count($vals)) {
            $tcpRaw = array_combine($names, $vals);
            $tcp = ['established' => isset($tcpRaw['CurrEstab']) ? (int) $tcpRaw['CurrEstab'] : null, 'retrans_pct' => null];
            if (isset($tcpRaw['OutSegs'], $tcpRaw['RetransSegs'])) {
                $next['tcp_out'] = (int) $tcpRaw['OutSegs'];
                $next['tcp_retrans'] = (int) $tcpRaw['RetransSegs'];
                $dOut = $delta('tcp_out');
                $dRe  = $delta('tcp_retrans');
                if ($dOut !== null && $dRe !== null && $dOut > 0) {
                    $tcp['retrans_pct'] = round($dRe * 100 / $dOut, 2);
                }
            }
            $ctCount = @file_get_contents('/proc/sys/net/netfilter/nf_conntrack_count');
            $ctMax   = @file_get_contents('/proc/sys/net/netfilter/nf_conntrack_max');
            if (is_string($ctCount) && is_string($ctMax) && (int) $ctMax > 0) {
                $tcp['conntrack'] = (int) $ctCount;
                $tcp['conntrack_max'] = (int) $ctMax;
            }
            $sys['tcp'] = $tcp;
        }
    }

    $ngx = hbNginxStatus();
    if ($ngx !== null) {
        $next['ngx_req'] = $ngx['requests'];
        $dReq = $delta('ngx_req');
        unset($ngx['requests']);
        $ngx['req_per_sec'] = $dReq === null ? null : round($dReq / $dt, 1);
        $sys['nginx'] = $ngx;
    }

    $ffmpegPids = [];
    $procs = hbProcCounts($ffmpegPids);
    if ($procs !== null) {
        $sys['procs'] = $procs;
        $sys['ffmpeg'] = hbFfmpegInfo($prev, $next, $ffmpegPids);
    }

    return $sys;
}

function hbStableLoad()
{
    $raw  = @file_get_contents(HB_STABLE_FILE);
    $data = is_string($raw) ? json_decode($raw, true) : null;

    return is_array($data) ? $data : [];
}

function hbStableSave($stamp, array $facts)
{
    $tmp = HB_STABLE_FILE . '.' . getmypid();
    $payload = json_encode(['t' => time(), 'stamp' => $stamp, 'facts' => $facts]);
    if ($payload === false || @file_put_contents($tmp, $payload) === false) {
        return;
    }
    if (!@rename($tmp, HB_STABLE_FILE)) {
        @unlink($tmp);
    }
}

function hbConfNewest()
{
    $max = 0;
    foreach (array_merge(
        (array) @glob(HB_NGINX_CONF_DIR . '/*.conf'),
        (array) @glob(HB_NGINX_CONF_DIR . '/ports/*.conf')
    ) as $file) {
        $mt = @filemtime($file);
        if (is_int($mt) && $mt > $max) {
            $max = $mt;
        }
    }

    return $max;
}

function hbStableStamp($certPath)
{
    $mt = @filemtime($certPath);
    $sz = @filesize($certPath);

    return hbConfNewest() . ':' . (is_int($mt) ? $mt : 0) . ':' . (is_int($sz) ? $sz : 0);
}

function hbStableFresh()
{
    $certPath  = hbSslCertPath();
    $sslPorts  = hbScanListenPorts(true);
    $quicPorts = hbScanQuicPorts();

    return [
        'cert_path'  => $certPath,
        'ssl_ports'  => $sslPorts,
        'http_ports' => hbScanListenPorts(false),
        'cert'       => hbScanCertFile(),
        'http2'      => hbScanNginxHttp2(),
        'quic_ports' => $quicPorts,
        'alt_svc'    => hbScanAltSvc(),
        'nginx_ipv6' => hbScanNginxIpv6(),
        'udp_ports'  => hbScanUdpBound(array_values(array_unique(array_merge($sslPorts, $quicPorts)))),
    ];
}

function hbStableFacts()
{
    static $memo = null;
    if ($memo !== null) {
        return $memo;
    }

    $cached = hbStableLoad();
    $facts  = (isset($cached['facts']) && is_array($cached['facts'])) ? $cached['facts'] : null;
    $certPath = (is_array($facts) && isset($facts['cert_path']) && is_string($facts['cert_path']) && $facts['cert_path'] !== '')
        ? $facts['cert_path']
        : hbSslCertPath();
    $stamp = hbStableStamp($certPath);
    $age   = (isset($cached['t']) && is_numeric($cached['t'])) ? time() - (int) $cached['t'] : null;
    $usable = is_array($facts)
        && ($cached['stamp'] ?? '') === $stamp
        && $age !== null && $age >= 0 && $age < HB_STABLE_SEC
        && array_key_exists('cert', $facts)
        && array_key_exists('http2', $facts)
        && array_key_exists('alt_svc', $facts)
        && array_key_exists('nginx_ipv6', $facts)
        && isset($facts['ssl_ports'], $facts['http_ports'], $facts['quic_ports'], $facts['udp_ports'])
        && is_array($facts['ssl_ports']) && is_array($facts['http_ports'])
        && is_array($facts['quic_ports']) && is_array($facts['udp_ports']);
    if ($usable) {
        return $memo = $facts;
    }

    $fresh = hbStableFresh();
    // Parse do certificado falhou com o arquivo no disco: não grava, senão fica uma hora sem SSL.
    if (!($fresh['cert'] === null && is_file($fresh['cert_path']))) {
        hbStableSave(hbStableStamp($fresh['cert_path']), $fresh);
    }

    return $memo = $fresh;
}

function hbListenPorts($wantSsl)
{
    $facts = hbStableFacts();

    return $wantSsl ? $facts['ssl_ports'] : $facts['http_ports'];
}

function hbReadCertFile()
{
    return hbStableFacts()['cert'];
}

function hbNginxListensIpv6()
{
    return !empty(hbStableFacts()['nginx_ipv6']);
}

function hbNginxHttp2()
{
    return !empty(hbStableFacts()['http2']);
}

$startedAt = isset($_SERVER['REQUEST_TIME_FLOAT']) ? (float) $_SERVER['REQUEST_TIME_FLOAT'] : microtime(true);
$hardStop  = $startedAt + HB_TOTAL_BUDGET_SEC;

// Reserva do PHP acima do orçamento próprio: o corte real é o hardStop; isto só evita fatal no meio da rodada.
@set_time_limit(HB_TOTAL_BUDGET_SEC + 20);

if (!function_exists('proc_open')) {
    http_response_code(500);
    echo json_encode([
        'heartbeat_version' => HEARTBEAT_PROTOCOL_VERSION,
        'ips'               => [],
        'error'             => 'proc_open indisponivel (disable_functions no php.ini)',
    ], JSON_UNESCAPED_UNICODE);
    exit;
}

$byAddr = [];
foreach (listPublicIpv4() as $addr) {
    $byAddr[$addr] = ['failed' => [], 'errors' => []];
}

// SSL e saúde saem antes dos pings: são rápidos (teto de HB_SSL_PROBE_BUDGET_SEC) e não dependem deles.
$ipv6Addrs = listPublicIpv6();
$sslInfo   = hbCollectSsl(array_merge(array_keys($byAddr), $ipv6Addrs));
$ipv6Info  = hbCollectIpv6($ipv6Addrs, $sslInfo['per_ip']);
$hbPrev = hbStateLoad();
$hbNow  = microtime(true);
$hbAge  = isset($hbPrev['t']) && is_numeric($hbPrev['t']) ? $hbNow - (float) $hbPrev['t'] : null;
if ($hbAge !== null && $hbAge >= 0 && $hbAge < HB_SYSTEM_MIN_INTERVAL_SEC && isset($hbPrev['system']) && is_array($hbPrev['system'])) {
    // Outro lote da mesma rodada: reaproveita a coleta, sem tocar em /proc nem regravar o estado.
    $sysInfo      = $hbPrev['system'];
    $nginxVersion = isset($hbPrev['nginx_ver']) && is_string($hbPrev['nginx_ver']) ? $hbPrev['nginx_ver'] : null;
    $nginxH3      = isset($hbPrev['nginx_h3']) ? (bool) $hbPrev['nginx_h3'] : null;
} else {
    $hbNext       = ['t' => $hbNow];
    $sysInfo      = hbCollectSystem($hbPrev, $hbNext);
    $nginxVersion = hbNginxVersion($hbPrev, $hbNext);
    $nginxH3      = isset($hbNext['nginx_h3']) ? (bool) $hbNext['nginx_h3'] : null;
    $hbNext['system'] = $sysInfo;
    hbStateSave($hbNext);
}
$quicInfo  = hbCollectQuic($nginxH3);
$http2Info = ['enabled' => hbNginxHttp2()];

if ($byAddr === []) {
    echo json_encode([
        'heartbeat_version' => HEARTBEAT_PROTOCOL_VERSION,
        'ips'               => [],
        'partial'           => false,
        'ssl'               => $sslInfo['summary'],
        'ipv6'              => $ipv6Info,
        'http2'             => $http2Info,
        'quic'              => $quicInfo,
        'system'            => $sysInfo,
        'elapsed_ms'        => (int) round((microtime(true) - $startedAt) * 1000),
    ], JSON_UNESCAPED_UNICODE);
    exit;
}

$pairs = [];
foreach ($byAddr as $addr => $status) {
    foreach ($ipServer as $key => $checkIp) {
        // O array devolve chave numérica como int; o painel compara nomes de provedor como string.
        $pairs[] = ['addr' => $addr, 'key' => (string) $key, 'target' => $checkIp];
    }
}
if (count($pairs) > HB_MAX_PAIRS) {
    http_response_code(444);
    exit;
}

// 1ª rodada: triagem de todos os pares, gastando no máximo o orçamento menos a reserva da 2ª.
$round       = runPingRound($pairs, HB_ROUND1, $hardStop - HB_ROUND2_RESERVE_SEC);
$failedPairs = $round['failed'];
$errorPairs  = $round['errors'];
$skipped     = $round['skipped'];

// 2ª rodada: repete falha e erro com mais pacotes e espera maior, antes de declarar o IP offline —
// elimina falso positivo por perda transitória e por erro momentâneo de ambiente.
$retryPairs = array_merge($failedPairs, $errorPairs);
if ($retryPairs !== []) {
    sleep(1);
    $round       = runPingRound($retryPairs, HB_ROUND2, $hardStop);
    $failedPairs = $round['failed'];
    $errorPairs  = $round['errors'];
    $skipped     = $round['skipped'];
}

foreach ($failedPairs as $pair) {
    $byAddr[$pair['addr']]['failed'][] = $pair['key'];
}
foreach ($errorPairs as $pair) {
    $byAddr[$pair['addr']]['errors'][] = $pair['key'];
}

$totalTargets = count($ipServer);
$response     = [];
foreach ($byAddr as $addr => $status) {
    $failedProviders = array_values(array_unique($status['failed']));
    $errorProviders  = array_values(array_unique($status['errors']));
    $measured        = $totalTargets - count($failedProviders) - count($errorProviders);

    if ($failedProviders !== []) {
        $result  = false;
        $message = 'Ping failed';
    } elseif ($measured <= 0) {
        // Nenhum provedor conseguiu medir este IP: indeterminado, não é bloqueio.
        $result  = false;
        $message = 'Ping not executed';
    } else {
        $result  = true;
        $message = 'Ping successful';
    }

    $response[] = [
        'ip'               => $addr,
        'result'           => $result,
        'message'          => $message,
        'failed_providers' => $failedProviders,
        'error_providers'  => $errorProviders,
    ] + $sslInfo['per_ip'][$addr];
}

$payload = [
    'heartbeat_version' => HEARTBEAT_PROTOCOL_VERSION,
    'ips'               => $response,
    // partial = algum par ficou sem medição por falta de tempo (entra em error_providers, nunca em failed).
    'partial'           => $skipped > 0,
    'ssl'               => $sslInfo['summary'],
    'ipv6'              => $ipv6Info,
    'http2'             => $http2Info,
    'quic'              => $quicInfo,
    'system'            => $sysInfo,
    'elapsed_ms'        => (int) round((microtime(true) - $startedAt) * 1000),
];
if ($nginxVersion !== null) {
    $payload['nginx_version'] = $nginxVersion;
}
echo json_encode($payload, JSON_UNESCAPED_UNICODE);
exit;
