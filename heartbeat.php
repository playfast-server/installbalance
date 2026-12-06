<?php
/** Protocolo heartbeat — manter igual a HEARTBEAT_PROTOCOL_VERSION em admin_heartbeat.php, admin_heartbeat_poll.php e check-heartbeat.php */
// > /home/xui/www/heartbeat.php; nano /home/xui/www/heartbeat.php
// Requer PHP 7.4+ (proc_open com array) e iputils-ping. Sem shell: cada ping é filho direto do PHP,
// com PID real, saída descartada e kill garantido — nada fica rodando depois da resposta.
const HEARTBEAT_PROTOCOL_VERSION = '3.8';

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

if ($byAddr === []) {
    echo json_encode([
        'heartbeat_version' => HEARTBEAT_PROTOCOL_VERSION,
        'ips'               => [],
        'partial'           => false,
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

$nginxVersion = null;
if (is_executable('/home/xui/bin/nginx/sbin/nginx')) {
    $nginxRaw = trim((string) @shell_exec('/home/xui/bin/nginx/sbin/nginx -v 2>&1'));
    if ($nginxRaw !== '' && preg_match('/nginx\/([\d.]+)/', $nginxRaw, $nginxMatch)) {
        $nginxVersion = $nginxMatch[1];
    }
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
    ];
}

$payload = [
    'heartbeat_version' => HEARTBEAT_PROTOCOL_VERSION,
    'ips'               => $response,
    // partial = algum par ficou sem medição por falta de tempo (entra em error_providers, nunca em failed).
    'partial'           => $skipped > 0,
    'elapsed_ms'        => (int) round((microtime(true) - $startedAt) * 1000),
];
if ($nginxVersion !== null) {
    $payload['nginx_version'] = $nginxVersion;
}
echo json_encode($payload, JSON_UNESCAPED_UNICODE);
exit;
