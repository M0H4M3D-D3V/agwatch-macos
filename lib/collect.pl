#!/usr/bin/perl
# Reads the agents' own login files and session logs (never writes to them),
# asks each provider for its limits, and renders panel.html / title.txt /
# data.json into the state directory. Core Perl modules only.
use strict; use warnings;
use JSON::PP; use Storable qw(retrieve nstore); use File::Find; use POSIX qw(mktime strftime);
use Time::Local qw(timegm); use Compress::Zlib ();
use Digest::SHA qw(sha256_hex);

my ($CONF, $STATE, $LIB) = @ARGV;
die "usage: collect.pl CONFIG STATE_DIR LIB_DIR\n" unless $LIB;
umask 077;
my $NOW  = time;
my $KEEP = $NOW - 31 * 86400;
my $FLOOR = 180;    # seconds between two requests to the same provider
my $J    = JSON::PP->new->ascii->canonical->allow_nonref;

# ---------- config: parsed as data, never executed ----------
my %C;
if (open my $fh, '<', $CONF) {
    while (<$fh>) {
        next unless /^\s*([A-Z_]+)\s*=\s*(.*?)\s*$/;
        my ($k, $v) = ($1, $2);
        $v =~ s/^(["'])(.*)\1$/$2/;
        $v =~ s/^~(?=\/|$)/$ENV{HOME}/;
        $C{$k} = $v if length $v;
    }
}
my $HOME_DIR = $C{AGENTS_HOME} || $ENV{HOME};
my $CLAUDE   = $C{CLAUDE_DIR}        || "$HOME_DIR/.claude";
my $CODEX    = $C{CODEX_DIR}         || "$HOME_DIR/.codex";
my $OCDATA   = $C{OPENCODE_DATA_DIR} || "$HOME_DIR/.local/share/opencode";
my $VER      = do { my $v = ''; if (open my $fh, '<', "$LIB/../VERSION") { $v = <$fh> // ''; $v =~ s/\s+//g } $v || 'dev' };
my $UA       = $C{USER_AGENT}        || "agwatch-macos/$VER";
my %URL = (
    anthropic     => 'https://api.anthropic.com/api/oauth/usage',
    openai        => 'https://chatgpt.com/backend-api/wham/usage',
    zai           => 'https://api.z.ai/api/monitor/usage/quota/limit',
    zhipu         => 'https://open.bigmodel.cn/api/monitor/usage/quota/limit',
    'opencode-go' => 'https://opencode.ai/inference/go/v1/usage',
);
# Tests only: send every request to a local mock server.
if (my $m = $ENV{AGWATCH_MACOS_MOCK}) {
    die "mock must be localhost\n" unless $m =~ m{^http://127\.0\.0\.1:\d+$};
    $URL{$_} = "$m/$_" for keys %URL;
}

my $DBFILE = "$STATE/usage.db";
my $S = -s $DBFILE ? eval { retrieve($DBFILE) } : undef;
my $VERSION = 1;
$S = { v => $VERSION } unless ref $S eq 'HASH' && ($S->{v} // 0) == $VERSION;
$S->{files} ||= {}; $S->{ev} ||= {}; $S->{prov} ||= {};

# ---------- helpers ----------
sub slurp_json {
    my ($p) = @_;
    open my $fh, '<:raw', $p or return;
    local $/; my $t = <$fh>;
    return eval { decode_json($t) };
}
sub spew {
    my ($p, $t) = @_;
    open my $fh, '>:raw', "$p.tmp" or die "write $p: $!\n";
    print {$fh} $t; close $fh or die "write $p: $!\n";
    rename "$p.tmp", $p or die "rename $p: $!\n";
}
sub save_state { nstore($S, "$DBFILE.tmp"); rename "$DBFILE.tmp", $DBFILE or die "rename $DBFILE: $!\n" }
sub epoch {    # ISO-8601, seconds or milliseconds -> epoch seconds
    my ($t) = @_;
    return unless defined $t && !ref $t;
    return $t > 1e11 ? int($t / 1000) : int($t) if $t =~ /^\d+(?:\.\d+)?$/ && $t > 0;
    return unless $t =~ /^(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d):(\d\d)(?:\.\d+)?(Z|[+-]\d\d:?\d\d)?$/;
    my $e = eval { timegm($6, $5, $4, $3, $2 - 1, $1) } // return;
    my $z = $7 // 'Z';
    if ($z =~ /^([+-])(\d\d):?(\d\d)$/) { $e -= ($1 eq '-' ? -1 : 1) * ($2 * 3600 + $3 * 60) }
    return $e;
}
sub num { my ($v) = @_; defined $v && !ref $v && $v =~ /^-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?$/ ? $v + 0 : undef }
sub base { my ($p) = @_; $p =~ s{\\+}{/}g; $p =~ s{/+$}{}; $p =~ s{.*/}{}; length $p ? $p : 'unknown' }
sub unq { my ($s) = @_; my $r = eval { $J->decode(qq("$s")) }; defined $r ? $r : $s }
sub title { join ' ', map { ucfirst } split /[\s_:\/-]+/, $_[0] }
sub win {
    my ($label, $pct, $reset) = @_;
    $pct = num($pct); return () unless defined $pct;
    $pct = 0 if $pct < 0; $pct = 100 if $pct > 100;
    $reset = epoch($reset);
    ($pct, $reset) = (0, undef) if $reset && $reset <= $NOW;    # window already rolled over
    return { label => $label, usedPercent => $pct, resetAt => $reset ? $reset * 1000 : undef };
}
sub span_label {
    my ($sec) = @_;
    return 'Usage limit' unless $sec;
    return '5 hour usage limit' if abs($sec - 18000) < 600;
    return 'Weekly usage limit' if abs($sec - 604800) < 7200;
    return 'Monthly usage limit' if $sec > 27 * 86400 && $sec < 32 * 86400;
    return $sec % 86400 ? sprintf('%g hour limit', $sec / 3600) : sprintf('%d day limit', $sec / 86400);
}

# ---------- 1. local usage from session logs ----------
# Event: [time, agent, session, project, provider, model, in, out, cached, written, written1h, cost]
sub tail_file {
    my ($path, $agent, $parse) = @_;
    my @st = stat $path or return;
    return if $st[9] < $KEEP;
    my $f = $S->{files}{$path};
    # Same file, only longer: continue from the last offset. Otherwise start over.
    $f = $S->{files}{$path} = { off => 0, ino => $st[1] }
        if !$f || $f->{ino} != $st[1] || $f->{off} > $st[7];
    $f->{seen} = $NOW;
    return if $f->{off} == $st[7];
    open my $fh, '<:raw', $path or return;
    seek $fh, $f->{off}, 0;
    while (my $l = <$fh>) {
        last unless substr($l, -1) eq "\n";    # half-written last line: next time
        $f->{off} += length $l;
        $parse->($l, $f, $path);
    }
}
sub parse_claude {
    my ($l, $f, $path) = @_;
    # Quotes inside JSON strings are escaped, so these only match real keys.
    # Regexes instead of a JSON decode: session logs run to gigabytes.
    return if index($l, '"type":"assistant"') < 0;
    my $u = rindex $l, '"usage":{'; return if $u < 0;
    my $use = substr $l, $u, 1500;
    my ($model) = $l =~ /"model":"([^"]+)"/ or return;
    return if $model =~ /^</;
    my $ts; $ts = $1 while $l =~ /"timestamp":"([^"]+)"/g;
    my $t = epoch($ts) or return;
    return if $t < $KEEP;
    my %n;
    for my $k (qw(input_tokens output_tokens cache_read_input_tokens cache_creation_input_tokens ephemeral_1h_input_tokens)) {
        $n{$k} = $use =~ /"$k":(\d+)/ ? $1 + 0 : 0;
    }
    my ($id) = $l =~ /"id":"(msg_[^"]+)"/;
    my $cwd; $cwd = $1 while $l =~ /"cwd":"((?:[^"\\]|\\.)*)"/g;
    my $sid; $sid = $1 while $l =~ /"sessionId":"([^"]+)"/g;
    $sid ||= base($path);
    # One API call is logged once per content block with the same message id.
    my $key = 'c:' . ($id || "$path:$f->{off}");
    my $old = $S->{ev}{$key};
    return if $old && $old->[7] > $n{output_tokens};
    ($t, $sid) = ($old->[0], $old->[2]) if $old;
    $S->{ev}{$key} = [ $t, 'claude', $sid, defined $cwd ? base(unq($cwd)) : '', 'anthropic', $model,
        @n{qw(input_tokens output_tokens cache_read_input_tokens cache_creation_input_tokens ephemeral_1h_input_tokens)}, undef ];
}
sub parse_codex {
    my ($l, $f, $path) = @_;
    my $head = substr $l, 0, 200;
    if ($head =~ /"type":"(?:turn_context|session_meta)"/) {
        $f->{model} = $1 if $head =~ /turn_context/ && $l =~ /"model":"([^"]+)"/;
        $f->{cwd}   = base(unq($1)) if $l =~ /"cwd":"((?:[^"\\]|\\.)*)"/;
        $f->{sid} ||= $1 if $head =~ /session_meta/ && $l =~ /"id":"([^"]+)"/;
        return;
    }
    return if index($l, '"type":"token_count"') < 0;
    my ($ts) = $l =~ /"timestamp":"([^"]+)"/; my $t = epoch($ts) or return;
    if ($l =~ /"rate_limits":\{/ && $t > ($S->{codex_rl_at} // 0)) {
        my $d = eval { decode_json($l) };
        my $r = $d && $d->{payload}{rate_limits};
        if ($r && ($r->{limit_id} // 'codex') eq 'codex' && ($r->{primary} || $r->{secondary})) {
            $S->{codex_rl} = $r; $S->{codex_rl_at} = $t;
        }
    }
    return if $t < $KEEP;
    my ($last)  = $l =~ /"last_token_usage":\{([^}]*)\}/ or return;
    my ($total) = $l =~ /"total_token_usage":\{([^}]*)\}/;
    my %n = map { $_ => ($last =~ /"$_":(\d+)/ ? $1 + 0 : 0) }
        qw(input_tokens cached_input_tokens cache_write_input_tokens output_tokens);
    return unless $n{input_tokens} || $n{output_tokens};
    my $tt = ($total // '') =~ /"total_tokens":(\d+)/ ? $1 : "o$f->{off}";
    my $sid = $f->{sid} || base($path);
    # Repeated token_count lines carry an unchanged running total: same call.
    my $key = "x:$sid:$tt";
    return if $S->{ev}{$key};
    my $in = $n{input_tokens} - $n{cached_input_tokens} - $n{cache_write_input_tokens};
    $S->{ev}{$key} = [ $t, 'codex', $sid, $f->{cwd} // '', 'openai', $f->{model} // '',
        $in > 0 ? $in : 0, @n{qw(output_tokens cached_input_tokens cache_write_input_tokens)}, 0, undef ];
}
sub scan_opencode {
    my $db = "$OCDATA/opencode.db";
    my @st = stat $db or return;
    my $sig = "$st[7]:$st[9]";
    return if ($S->{oc_sig} // '') eq $sig;
    my $since = (($S->{oc_last} // 0) > $KEEP ? $S->{oc_last} - 3600 : $KEEP) * 1000;
    (my $uri = $db) =~ s/([^A-Za-z0-9\/._-])/sprintf '%%%02X', ord $1/ge;
    # immutable=1: no locks and no -shm/-wal files, so a live OpenCode is never touched.
    my $sql = <<"SQL";
SELECT m.id, m.session_id, m.time_created,
 replace(replace(COALESCE(NULLIF(p.name,''), s.directory, ''),char(9),' '),char(10),' '),
 COALESCE(json_extract(m.data,'\$.providerID'),''), COALESCE(json_extract(m.data,'\$.modelID'),''),
 COALESCE(json_extract(m.data,'\$.tokens.input'),0), COALESCE(json_extract(m.data,'\$.tokens.output'),0)
  + COALESCE(json_extract(m.data,'\$.tokens.reasoning'),0),
 COALESCE(json_extract(m.data,'\$.tokens.cache.read'),0), COALESCE(json_extract(m.data,'\$.tokens.cache.write'),0),
 COALESCE(json_extract(m.data,'\$.cost'),0)
FROM message m LEFT JOIN session s ON m.session_id=s.id LEFT JOIN project p ON s.project_id=p.id
WHERE m.time_created >= $since AND json_valid(m.data) AND json_extract(m.data,'\$.role')='assistant';
SQL
    my $pid = open my $fh, '-|';
    return unless defined $pid;
    if (!$pid) {
        open STDERR, '>', '/dev/null';
        no warnings 'exec';
        exec 'sqlite3', '-batch', '-noheader', '-separator', "\t", "file:$uri?mode=ro&immutable=1", $sql;
        POSIX::_exit(127);
    }
    my @rows = <$fh>;
    unless (close $fh) { warn "OpenCode database could not be read\n"; return }
    for (@rows) {
        chomp; my @r = split /\t/, $_, -1; next unless @r == 11;
        my $t = int($r[2] / 1000);
        next unless $r[6] || $r[7] || $r[8];
        $S->{ev}{"o:$r[0]"} = [ $t, 'opencode', $r[1], base($r[3]), $r[4], $r[5],
            $r[6] + 0, $r[7] + 0, $r[8] + 0, $r[9] + 0, 0, $r[10] > 0 ? $r[10] + 0 : undef ];
        $S->{oc_last} = $t if $t > ($S->{oc_last} // 0);
    }
    $S->{oc_sig} = $sig;
}

sub scan_usage {
    for ([ "$CLAUDE/projects", 'claude', \&parse_claude ], [ "$CODEX/sessions", 'codex', \&parse_codex ]) {
        my ($dir, $agent, $fn) = @$_;
        next unless -d $dir;
        find({ no_chdir => 1, wanted => sub { tail_file($_, $agent, $fn) if /\.jsonl$/ && -f $_ && !-l $_ } }, $dir);
    }
    scan_opencode();
    delete $S->{ev}{$_}    for grep { $S->{ev}{$_}[0] < $KEEP } keys %{ $S->{ev} };
    delete $S->{files}{$_} for grep { ($S->{files}{$_}{seen} // 0) < $NOW - 86400 } keys %{ $S->{files} };
}

# ---------- 2. prices ($ per token) ----------
# lib/pricing.json is the list agwatch-cli ships, and the matching follows its
# model-pricing.ts, so both tools show the same costs.
sub load_prices {
    my $p = "$LIB/pricing.json";
    my @st = stat $p or return $S->{prices} || {};
    my $sig = "$st[7]:$st[9]";
    return $S->{prices} if $S->{prices} && ($S->{prices_at} // '') eq $sig;
    my $d = slurp_json($p) or return $S->{prices} || {};
    @$S{qw(prices prices_at)} = ($d->{pricing} || {}, $sig);
    return $S->{prices};
}
sub model_key {
    my $k = lc shift;
    $k =~ s{.*/}{}; $k =~ s/\[[^\]]*\]$//;
    $k =~ s/^(?:[a-z-]+\.)+(?=[a-z])//;    # bedrock: us.anthropic.claude-...
    $k =~ s/\@/-/;
    if ($k =~ /^claude/) { $k =~ s/-v\d+(?::\d+)?$//; 1 while $k =~ s/(\d)\.(\d)/$1-$2/ }
    return $k;
}
sub undated { my $k = shift; $k =~ s/-(?:20\d{6}|20\d\d-\d\d-\d\d)$//; $k =~ s/-latest$//; $k }
sub family {
    my $k = shift;
    return if $k !~ /^(?:claude|gpt|glm|gemini|grok|kimi|minimax|deepseek)/ || $k =~ /\d+b\b/;
    my @v = $k =~ /(\d+)/g or return;
    $k =~ s/\d+//g; $k =~ s/[^a-z]+/-/g; $k =~ s/-$//;
    return ($k, \@v);
}
sub vercmp {
    my ($x, $y) = @_;
    for my $i (0 .. (@$x > @$y ? $#$x : $#$y)) { my $d = ($x->[$i] // 0) <=> ($y->[$i] // 0); return $d if $d }
    return 0;
}
my %price_memo;
sub price_for {    # undef when no list knows the model
    my ($m, $P) = @_;
    return $price_memo{$m} if exists $price_memo{$m};
    return $price_memo{$m} = do {
        my $k = model_key($m);
        my $hit = $P->{$k};
        $hit ||= { input => 0, output => 0, cachedInput => 0, cachedWrite => 0 } if $k =~ /[-:]free$/;
        $hit ||= $P->{ $k = undated($k) };
        if (!$hit && $k =~ /^(.+)-fast$/) { $hit = price_for($1, $P); $hit = $hit->{priority} if $hit && $hit->{priority} }
        my $v = $k;
        while (!$hit && $v =~ s/-(?:thinking|preview|exp|experimental|minimal|low|medium|high|xhigh|max)$//) { $hit = $P->{$v} }
        if (!$hit && (my ($fam, $want) = family($k))) {    # newer than the list: closest version of the same line
            my @m = sort { vercmp($a->[0], $b->[0]) } map { my ($f, $n) = family(undated($_)); $f && $f eq $fam ? [ $n, $_ ] : () } keys %$P;
            my ($older) = grep { vercmp($_->[0], $want) <= 0 } reverse @m;
            $hit = $P->{ ($older || $m[0])->[1] } if @m;
        }
        $hit;
    };
}
sub cost_of {
    my ($e, $P) = @_;
    return $e->[11] if defined $e->[11];
    my $p = price_for($e->[5], $P) or return 0;
    $p = $p->{above} if $p->{above} && $e->[6] + $e->[8] + $e->[9] > $p->{above}{tokens};
    my $h = $e->[10] > $e->[9] ? $e->[9] : $e->[10];
    return $e->[6] * $p->{input} + $e->[7] * $p->{output} + $e->[8] * $p->{cachedInput}
        + ($e->[9] - $h) * $p->{cachedWrite} + $h * ($p->{cachedWrite1h} // $p->{cachedWrite});
}
my %AGENT = (claude => 'Claude Code', codex => 'Codex', opencode => 'OpenCode');
sub analytics {
    my ($since, $P) = @_;
    my %sum = map { $_ => 0 } qw(cost inputTokens outputTokens cachedTokens calls);
    my (%all, %g);
    for my $e (values %{ $S->{ev} }) {
        next if $e->[0] < $since;
        my $c = cost_of($e, $P);
        my $s = "$e->[1]\t$e->[2]";
        $all{$s} = 1;
        $sum{cost} += $c; $sum{calls}++;
        $sum{inputTokens} += $e->[6]; $sum{outputTokens} += $e->[7]; $sum{cachedTokens} += $e->[8];
        for ([ agent => $AGENT{ $e->[1] } ], [ model => $e->[5] || 'Unknown model' ], [ project => $e->[3] || 'Unknown project' ]) {
            my $r = $g{ $_->[0] }{ $_->[1] } ||= { name => $_->[1], id => $e->[1], cost => 0, inputTokens => 0, outputTokens => 0, calls => 0, s => {} };
            $r->{cost} += $c; $r->{inputTokens} += $e->[6]; $r->{outputTokens} += $e->[7]; $r->{calls}++; $r->{s}{$s} = 1;
        }
    }
    $sum{sessions} = keys %all;
    my %o = (usage => \%sum);
    for my $k (qw(agent model project)) {
        my @r = sort { $b->{cost} <=> $a->{cost} || $a->{name} cmp $b->{name} } values %{ $g{$k} || {} };
        $#r = 19 if @r > 20;
        $_->{sessions} = keys %{ delete $_->{s} } for @r;
        $o{$k} = \@r;
    }
    my $tot = 0; $tot += $_->{inputTokens} + $_->{outputTokens} for @{ $o{agent} };
    $o{mix} = [ map { { id => $_->{id}, name => $_->{name}, percent => $tot ? ($_->{inputTokens} + $_->{outputTokens}) / $tot * 100 : 0 } } @{ $o{agent} } ];
    return \%o;
}

# ---------- 3. provider limits ----------
sub parse_anthropic {
    my ($d) = @_; my @w;
    for my $l (@{ ref $d->{limits} eq 'ARRAY' ? $d->{limits} : [] }) {
        next unless ref $l eq 'HASH';
        my $kind = $l->{kind} // $l->{group} // '';
        my $m = ref $l->{scope} eq 'HASH' ? $l->{scope}{model} : undef;
        my $name = ref $m eq 'HASH' ? $m->{display_name} // $m->{id} : $m;
        my $label = $name ? "Weekly - $name" : $kind =~ /session|five/ ? '5 hour usage limit'
            : $kind =~ /week|seven/ ? ($kind =~ /scoped/ ? 'Weekly - scoped' : 'Weekly usage limit') : title($kind || 'Usage limit');
        push @w, win($label, $l->{percent} // $l->{utilization}, $l->{resets_at});
    }
    return @w if @w;
    for my $k (sort keys %$d) {
        next unless $k =~ /^(five_hour|seven_day)(?:_(\w+))?$/ && ref $d->{$k} eq 'HASH';
        my $label = $1 eq 'five_hour' ? '5 hour usage limit' : $2 ? 'Weekly - ' . title($2) : 'Weekly usage limit';
        push @w, win($label, $d->{$k}{utilization}, $d->{$k}{resets_at});
    }
    return @w;
}
sub parse_openai {
    my ($d) = @_; my $r = $d->{rate_limit}; return unless ref $r eq 'HASH';
    return map { my $w = $r->{"${_}_window"};
        ref $w eq 'HASH' ? win(span_label($w->{limit_window_seconds}), $w->{used_percent},
            $w->{reset_at} // ($w->{reset_after_seconds} ? $NOW + $w->{reset_after_seconds} : undef)) : () } qw(primary secondary);
}
sub parse_zai {
    my ($d) = @_; my $ls = ref $d->{data} eq 'HASH' ? $d->{data}{limits} : undef; my @w;
    for my $l (@{ ref $ls eq 'ARRAY' ? $ls : [] }) {
        my ($t, $u, $n) = ($l->{type} // '', $l->{unit} // 0, $l->{number} // 1);
        my $label = $t eq 'TIME_LIMIT' ? 'Monthly web tools' : $u == 3 ? span_label($n * 3600)
            : $u == 6 ? span_label($n * 604800) : $u == 5 ? 'Monthly usage limit' : title(lc $t);
        push @w, win($label, $l->{percentage}, $l->{nextResetTime});
    }
    return @w;
}
sub parse_ocgo {
    my ($d) = @_; my $u = ref $d->{usage} eq 'HASH' ? $d->{usage} : return;
    my %l = (rolling => '5 hour usage limit', weekly => 'Weekly usage limit', monthly => 'Monthly usage limit');
    return map { ref $u->{$_} eq 'HASH' ? win($l{$_}, $u->{$_}{percent}, $u->{$_}{resetsAt}) : () } qw(rolling weekly monthly);
}

# Claude Code names the Keychain item after its config folder: the plain name for
# the default folder, plus a hash for any other. Another folder is another
# account, so a custom agents' home never falls back to the plain name.
sub claude_keychain {
    return if ($C{KEYCHAIN} // '') =~ /^(?:off|no|0)$/i || !($^O eq 'darwin' || $ENV{AGWATCH_MACOS_MOCK});
    return if ($S->{keychain_retry} // 0) > $NOW || !-d $CLAUDE;    # no Claude Code here, no question
    my $hashed = 'Claude Code-credentials-' . substr(sha256_hex($CLAUDE), 0, 8);
    for my $item ($CLAUDE eq "$ENV{HOME}/.claude" ? 'Claude Code-credentials' : (), $hashed) {
        my $pid = open my $fh, '-|';
        return unless defined $pid;
        if (!$pid) {
            open STDERR, '>', '/dev/null';
            no warnings 'exec';
            exec 'security', 'find-generic-password', '-s', $item, '-w';
            POSIX::_exit(127);
        }
        # macOS may ask the user for permission here: wait a minute, not forever.
        my $t = eval { local $SIG{ALRM} = sub { die "timeout\n" }; alarm 60; local $/; my $r = <$fh>; alarm 0; $r };
        kill 'TERM', $pid unless defined $t || !$@;
        close $fh; my $code = $? >> 8;
        my $d = defined $t && $code == 0 ? eval { decode_json($t) } : undef;
        return $d->{claudeAiOauth} if ref $d eq 'HASH' && $d->{claudeAiOauth};
        next if $code == 44;                        # no such item
        $S->{keychain_retry} = $NOW + 3600; return; # refused or locked: do not ask again every few minutes
    }
    return;
}
sub credentials {
    my @p;
    my $oc = slurp_json("$OCDATA/auth.json") || {};
    my $cl = (slurp_json("$CLAUDE/.credentials.json") || {})->{claudeAiOauth};
    # On a Mac, Claude Code normally keeps its login in the Keychain instead.
    if (!$cl || !$cl->{accessToken} || (epoch($cl->{expiresAt}) // $NOW + 1) <= $NOW) {
        my $k = claude_keychain();
        $cl = $k if $k && $k->{accessToken} && (!$cl || (epoch($k->{expiresAt}) // 0) > (epoch($cl->{expiresAt}) // 0));
    }
    push @p, { id => 'anthropic', name => 'Anthropic', key => $cl->{accessToken}, exp => epoch($cl->{expiresAt}),
        renew => 'Open Claude Code once to renew it.', head => ['anthropic-beta: oauth-2025-04-20'],
        ua => $C{CLAUDE_USER_AGENT}, parse => \&parse_anthropic } if $cl && $cl->{accessToken};

    my $cx = (slurp_json("$CODEX/auth.json") || {})->{tokens};
    my ($tok, $acc, $exp) = $cx ? @$cx{qw(access_token account_id)} : ();
    if ($tok && $tok =~ /^[^.]+\.([^.]+)\./) {    # JWT: read the expiry only
        (my $b = $1) =~ tr{-_}{+/};
        require MIME::Base64;
        my $c = eval { decode_json(MIME::Base64::decode_base64($b)) };
        $exp = $c->{exp} if $c;
    }
    my $o = $oc->{openai};
    if ($o && $o->{access} && (!$tok || ($exp && $exp <= $NOW && ($o->{accountId} // '') eq ($acc // '')))) {
        ($tok, $acc, $exp) = ($o->{access}, $o->{accountId}, epoch($o->{expires}));
    }
    push @p, { id => 'openai', name => 'OpenAI', key => $tok, exp => $exp, renew => 'Open Codex once to renew it.',
        head => [ $acc ? "chatgpt-account-id: $acc" : () ], parse => \&parse_openai } if $tok;

    for ([ 'zai-coding-plan', 'zai' ], [ 'zhipuai-coding-plan', 'zhipu' ]) {
        my $k = $oc->{ $_->[0] } or next; next unless $k->{key};
        push @p, { id => 'zai', name => 'Z.AI', url => $URL{ $_->[1] }, key => $k->{key}, head => [], parse => \&parse_zai };
        last;
    }
    push @p, { id => 'opencode-go', name => 'OpenCode Go', key => $oc->{'opencode-go'}{key}, head => [], parse => \&parse_ocgo }
        if $oc->{'opencode-go'} && $oc->{'opencode-go'}{key};
    my %off = map { $_ => 1 } split /[\s,]+/, $C{HIDE_PROVIDERS} // '';
    return grep { !$off{ $_->{id} } } @p;
}
sub start_request {
    my ($p) = @_;
    # A value that could break out of the quoted curl config is refused.
    for ($p->{key}, @{ $p->{head} }, $p->{ua} // $UA) { return if /["\\]|[^\x20-\x7e]/ }
    my $cfg = join "\n", 'silent', 'max-time = 20', ($ENV{AGWATCH_MACOS_MOCK} ? () : 'proto = "=https"'), 'write-out = "\n%{http_code}"',
        'url = "' . ($p->{url} || $URL{ $p->{id} }) . '"', 'user-agent = "' . ($p->{ua} // $UA) . '"',
        'header = "Accept: application/json"', qq(header = "Authorization: Bearer $p->{key}"),
        (map { qq(header = "$_") } @{ $p->{head} }), '';
    my $pid = open my $out, '-|';
    return unless defined $pid;
    if (!$pid) {    # token goes through stdin so it never shows up in `ps`
        open my $in, '|-', 'curl', '-q', '-K', '-' or POSIX::_exit(1);
        print {$in} $cfg; close $in; POSIX::_exit(0);
    }
    return $out;
}
sub fetch_limits {
    my @p = credentials();
    for my $p (@p) {
        my $c = $S->{prov}{ $p->{id} } ||= {};
        if ($p->{exp} && $p->{exp} <= $NOW) { $p->{err} = "Login token expired. $p->{renew}"; next }
        # One floor for everybody, so all providers are always asked together.
        # 3 minutes is what Claude's endpoint is reported to tolerate.
        next if ($c->{retry} // 0) > $NOW || ($c->{tried} // 0) > $NOW - $FLOOR;
        $c->{tried} = $NOW;
        $p->{ask} = 1;
    }
    save_state();    # before asking, so a killed run still counts as an attempt
    for my $p (grep { $_->{ask} } @p) {
        $p->{fh} = start_request($p) or $p->{err} = 'Request could not be started.';
    }
    my @out;
    for my $p (@p) {
        my $c = $S->{prov}{ $p->{id} };
        if (my $fh = $p->{fh}) {
            my $r = do { local $/; <$fh> } // ''; close $fh;
            my $code = $r =~ s/\n(\d{3})\s*\z// ? $1 : 0;
            my $d = $code == 200 ? eval { decode_json($r) } : undef;
            my @w = ref $d eq 'HASH' ? eval { $p->{parse}->($d) } : ();
            if (@w) { %$c = (limits => \@w, at => $NOW, tried => $NOW) }
            else {
                $c->{err} = $code == 200 ? 'The reply had no limits this script recognises.'
                    : $code == 401 ? 'Login was rejected.' . ($p->{renew} ? " $p->{renew}" : ' Check the key in OpenCode.')
                    : $code == 403 ? 'Access refused (HTTP 403).'
                    : $code == 429 ? 'Provider is rate limiting this check. Next try in 15 minutes.'
                    : $code ? "Provider answered HTTP $code." : 'No connection.';
                $c->{retry} = $NOW + 900 if $code == 429;
            }
        }
        my $err = $p->{err} // $c->{err} // ($c->{limits} ? undef : 'Waiting for the next check.');
        my ($lim, $at) = ($c->{limits}, $c->{at});
        # Codex writes its limits into every session log: use that when it is newer.
        if ($p->{id} eq 'openai' && $err && $S->{codex_rl} && $S->{codex_rl_at} > ($at // 0)) {
            my $r = $S->{codex_rl};
            $lim = [ map { my $w = $r->{$_}; ref $w ? win(span_label(($w->{window_minutes} // 0) * 60), $w->{used_percent}, $w->{resets_at}) : () } qw(primary secondary) ];
            $at = $S->{codex_rl_at}; $err .= ' Showing the last Codex session.';
        }
        $lim = [ map { win($_->{label}, $_->{usedPercent}, $_->{resetAt}) } @{ $lim || [] } ];
        push @out, { id => $p->{id}, name => $p->{name}, limits => $lim, observedAt => $at ? $at * 1000 : undef,
            state => $err ? (@$lim ? 'stale' : 'error') : 'ready', message => $err };
    }
    return \@out;
}

# ---------- 4. menu bar icon ----------
# An 18 pt gauge at 3x, black with alpha: macOS recolours it for light and dark
# menu bars. The filled part and the needle show the fullest limit.
sub icon_png {
    my ($pct) = @_;
    my ($N, $SS, $PI) = (54, 4, 4 * atan2(1, 1));
    my ($cx, $cy, $R, $half) = (9, 9.9, 7.1, 1.05);    # points
    my $at = sub { my $a = (225 - 270 * $_[0]) * $PI / 180; ($cx + $_[1] * cos $a, $cy - $_[1] * sin $a) };
    my $lvl = $pct / 100;
    my @cap = ([ $at->(0, $R) ], [ $at->(1, $R) ], [ $at->($lvl, $R) ]);
    my ($nx, $ny) = $at->($lvl, 4.3);
    my $near = sub { my ($x, $y, $p, $r) = @_; ($x - $p->[0])**2 + ($y - $p->[1])**2 <= $r * $r };
    my $raw = '';
    for my $py (0 .. $N - 1) {
        $raw .= "\0";
        for my $px (0 .. $N - 1) {
            my $sum = 0;
            for my $i (0 .. $SS * $SS - 1) {
                my $x = ($px + ($i % $SS + .5) / $SS) * 18 / $N;
                my $y = ($py + (int($i / $SS) + .5) / $SS) * 18 / $N;
                my ($dx, $dy) = ($x - $cx, $y - $cy);
                my $t = (225 - atan2(-$dy, $dx) * 180 / $PI); $t -= 360 if $t >= 360; $t += 360 if $t < 0;
                $t /= 270;                                  # 0..1 along the arc, more than 1 in the gap
                my $on = abs(sqrt($dx * $dx + $dy * $dy) - $R) <= $half;
                # needle: distance to the segment from the centre to ($nx, $ny)
                my ($vx, $vy) = ($nx - $cx, $ny - $cy);
                my $k = ($dx * $vx + $dy * $vy) / ($vx * $vx + $vy * $vy); $k = $k < 0 ? 0 : $k > 1 ? 1 : $k;
                my $needle = ($dx - $k * $vx)**2 + ($dy - $k * $vy)**2 <= .85**2 || $dx * $dx + $dy * $dy <= 1.55**2;
                my $full = $needle || ($lvl > 0 && (($on && $t <= $lvl) || $near->($x, $y, $cap[0], $half) || $near->($x, $y, $cap[2], $half)));
                $sum += $full ? 1 : (($on && $t <= 1) || $near->($x, $y, $cap[0], $half) || $near->($x, $y, $cap[1], $half)) ? .36 : 0;
            }
            $raw .= pack 'CC', 0, int($sum / ($SS * $SS) * 255 + .5);    # grey + alpha
        }
    }
    my $chunk = sub { my $d = $_[0] . $_[1]; pack('N', length $_[1]) . $d . pack('N', Compress::Zlib::crc32($d)) };
    return "\x89PNG\r\n\x1a\n" . $chunk->('IHDR', pack 'NNCCCCC', $N, $N, 8, 4, 0, 0, 0)
        . $chunk->('IDAT', Compress::Zlib::compress($raw)) . $chunk->('IEND', '');
}

# ---------- 5. render ----------
scan_usage();
my $prov = fetch_limits();
my $P    = load_prices();
my @lt   = localtime $NOW;
my $day0 = mktime(0, 0, 0, @lt[3, 4, 5], 0, 0, -1);
my $int  = 300;
if (open my $fh, '<', "$STATE/interval") { my $v = <$fh> // ''; $int = $1 if $v =~ /^(300|900|1800|3600)\s*$/ }
my $bar = 'text';    # percentages next to the icon, or 'icon' only
if (open my $fh, '<', "$STATE/menubar") { my $v = <$fh> // ''; $bar = $1 if $v =~ /^(text|icon)\s*$/ }
my $theme = 'auto';
if (open my $fh, '<', "$STATE/theme") { my $v = <$fh> // ''; $theme = $1 if $v =~ /^(auto|dark|light)\s*$/ }
my ($checked) = sort { $b <=> $a } map { $S->{prov}{ $_->{id} }{tried} // 0 } @$prov;
$checked ||= $NOW;
# Count from the last provider check: a refresh that only updated local usage
# does not push the next check back.
my $next = $checked + $int; $next = $NOW + $int if $next <= $NOW;
my %data = (
    providers => $prov, updatedAt => $NOW * 1000, checkedAt => $checked * 1000, nextAt => $next * 1000, floor => $FLOOR * 1000, interval => $int, theme => $theme, menubar => $bar, version => $VER, home => $HOME_DIR,
    ranges => { today => analytics($day0, $P), '7d' => analytics($NOW - 7 * 86400, $P), '30d' => analytics($NOW - 30 * 86400, $P) },
);
save_state();

my %mark = (openai => 'OA', anthropic => 'AN', zai => 'Z', 'opencode-go' => 'OC');
my @t; my $top = 0;
for my $p (@$prov) {    # the fullest window is the one that will stop you
    my ($max) = sort { $b <=> $a } map { $_->{usedPercent} } @{ $p->{limits} };
    next unless defined $max;    # nothing to show: the panel explains why
    $top = $max if $max > $top;
    push @t, sprintf '%s %.0f%%%s', $mark{ $p->{id} }, $max, $max >= 90 ? '!' : '';
}
my $title = join '  ', @t;
my $json = $J->encode(\%data);
spew("$STATE/data.json", $json);
(my $safe = $json) =~ s/([<>&])/sprintf '\\u%04x', ord $1/ge;    # cannot close the <script> tag
open my $th, '<:raw', "$LIB/panel.html" or die "panel.html missing\n";
my $html = do { local $/; <$th> };
my $i = index $html, '"__DATA__"'; die "bad template\n" if $i < 0;
substr($html, $i, 10) = $safe;
spew("$STATE/panel.html", $html);
spew("$STATE/icon.png", icon_png($top));
spew("$STATE/title.txt", "$NOW\n$title\n$next\n");
