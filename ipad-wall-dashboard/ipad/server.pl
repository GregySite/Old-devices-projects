#!/usr/bin/perl
# Dashboard server, iPad version (Perl 5.28 + curl, core modules only).
#
#   perl server.pl            -> listens on the port from config.json (8080 by default)
#
# Two processes: the parent serves HTTP (page + /api/*), the child refreshes the caches
# (weather, news, Keep list) by calling curl. The caches are JSON files in cache/.
# iOS 9 kills unknown daemons above 5 MB (Jetsam): the limit is raised to 64 MB BEFORE loading
# the modules and compiling the rest of the file (the file grew: without this, launchd saw it die at startup).
BEGIN { eval { syscall(440, 6, $$ + 0, 64, 0, 0) }; }
use strict;
use warnings;
use IO::Socket::INET;
use IO::Select;
use Socket qw(PF_INET SOCK_DGRAM SOL_SOCKET SO_REUSEADDR IPPROTO_IP IP_ADD_MEMBERSHIP INADDR_ANY inet_aton inet_ntoa sockaddr_in pack_ip_mreq);
use JSON::PP;
use POSIX qw(strftime);
use File::Basename qw(dirname);
use Time::HiRes qw(time sleep);
use Encode qw(decode);
use Unicode::Normalize qw(NFD);
use Fcntl qw(:flock);
use Digest::SHA qw(hmac_sha256_hex sha256_hex);

$| = 1;
my $HERE  = dirname(__FILE__);
my $WWW   = "$HERE/www";
my $CACHE = "$HERE/cache";
mkdir $CACHE unless -d $CACHE;
my $JSON = JSON::PP->new->utf8->canonical;
# Configuration: reloaded automatically when config.json changes (/settings page).
my ($CFG, $CFG_MTIME);
sub load_config {
    # inode + date + size: the date alone (to the second on iOS 9) misses two close saves,
    # and write_json replaces the file with a new one (new inode) on every write
    my @s = stat("$HERE/config.json");
    my $m = @s ? "$s[1]-$s[9]-$s[7]" : 0;
    return if defined $CFG_MTIME && $m eq $CFG_MTIME;
    my $c = read_json("$HERE/config.json") or do { die "config.json illisible\n" unless $CFG; return };
    $CFG = $c; $CFG_MTIME = $m;
    $CFG->{news} ||= {};
    $CFG->{news}{enabled} = 1 unless defined $CFG->{news}{enabled};
    $CFG->{news}{max}     ||= 8;
    $CFG->{news}{speed}   ||= 'normal';
    $CFG->{news}{exclude} ||= [];
    $CFG->{rss} = [ map { ref $_ ? $_ : { url => $_, name => '' } } @{ $CFG->{rss} || [] } ];
    $CFG->{keep} ||= {};
    $CFG->{keep}{show_checked} = 1 unless defined $CFG->{keep}{show_checked};
    $CFG->{keep}{allow_add}    = 1 unless defined $CFG->{keep}{allow_add};
    $CFG->{keep}{catalog}      = default_catalog() unless ref $CFG->{keep}{catalog} eq 'ARRAY';
    $CFG->{keep}{max_chips}  ||= 8;
    $CFG->{display} ||= {};
    for my $k (qw(clock weather keep tuya gear battery wifi fx)) { $CFG->{display}{$k} = 1 unless defined $CFG->{display}{$k}; }
    $CFG->{weather} ||= {};
    $CFG->{weather}{days} ||= 5;
    $CFG->{kiosk} ||= {};
    $CFG->{kiosk}{screen_on} = 1 unless defined $CFG->{kiosk}{screen_on};
    $CFG->{kiosk}{night} ||= { enabled => 0, from => '23:00', to => '07:00' };
}
sub jbool { return $_[0] ? JSON::PP::true : JSON::PP::false }
# Quick items of the shopping list (editable in the settings). Names in \x{...}: the file is not "use utf8".
sub default_catalog {
    return [ map { { name => $_, on => JSON::PP::true } }
             ('Water', 'Milk', 'Bread', 'Eggs', 'Butter', 'Cheese', 'Yogurt', 'Coffee', 'Fruit', 'Vegetables',
              'Pasta', 'Rice', 'Toilet paper', 'Laundry detergent') ];
}
# loose comparison: case, accents and spaces ignored ("cafe" = "Café")
sub knorm { my $s = lc NFD($_[0] // ''); $s =~ s/\p{Mn}//g; $s =~ s/\x{153}/oe/g; $s =~ s/^\s+|\s+$//g; $s =~ s/\s+/ /g; return $s; }

# ---------------------------------------------------------------- screen / kiosk mode
my $KIOSK_PLIST   = '/Library/LaunchDaemons/com.dashboard.kiosk.plist';
my $KIOSK_PARKED  = "$HERE/com.dashboard.kiosk.plist";
sub kiosk_enabled { return -e $KIOSK_PLIST ? 1 : 0 }
sub in_night {
    my $n = $CFG->{kiosk}{night} || {};
    return 0 unless $n->{enabled};
    my ($fh, $fm) = ($n->{from} // '23:00') =~ /^(\d{1,2}):(\d{2})$/ or return 0;
    my ($th, $tm) = ($n->{to}   // '07:00') =~ /^(\d{1,2}):(\d{2})$/ or return 0;
    my @lt = localtime(); my $now = $lt[2] * 60 + $lt[1];
    my ($a, $b) = ($fh * 60 + $fm, $th * 60 + $tm);
    return $a == $b ? 0 : $a < $b ? ($now >= $a && $now < $b ? 1 : 0) : ($now >= $a || $now < $b ? 1 : 0);
}
# "on": screen always on; "auto": normal sleep; "night": night pause (screen off)
sub screen_state { return in_night() ? 'night' : ($CFG->{kiosk}{screen_on} ? 'on' : 'auto'); }
# enables / disables the automatic launch, in the background so that the response goes out first
sub kiosk_set {
    my ($on) = @_;
    my $cmd;
    if ($on && !kiosk_enabled() && -e $KIOSK_PARKED) {
        $cmd = "mv '$KIOSK_PARKED' '$KIOSK_PLIST' && launchctl load '$KIOSK_PLIST'";
    } elsif (!$on && kiosk_enabled()) {
        $cmd = "launchctl unload '$KIOSK_PLIST'; mv '$KIOSK_PLIST' '$KIOSK_PARKED'; killall Kiosk";
    }
    return unless $cmd;
    logline("kiosk mode -> " . ($on ? "enabled" : "disabled"));
    system("(sleep 2; $cmd) >/dev/null 2>&1 &");
}
# the iPad's address on the local network, shown in the settings
sub lan_ip {
    my $s = IO::Socket::INET->new(PeerAddr => '192.0.2.1', PeerPort => 9, Proto => 'udp') or return undef;
    my $ip = $s->sockhost; close $s;
    return ($ip && $ip !~ /^(0\.|127\.)/) ? $ip : undef;
}
load_config();
my $PORT = $ENV{PORT} || $CFG->{port} || 8080;
my $CURL = -x "/usr/bin/curl" ? "/usr/bin/curl" : "curl";
# default alert zone: Jerusalem (in Hebrew, as in the official alerts)
my $JERUSALEM = "\x{5d9}\x{5e8}\x{5d5}\x{5e9}\x{5dc}\x{5d9}\x{5dd}";

# ---------------------------------------------------------------- utilitaires
sub read_json { my ($p) = @_; open(my $fh, '<', $p) or return undef; local $/; my $t = <$fh>; close $fh; my $d = eval { $JSON->decode($t) }; return $d; }
sub write_json { my ($p, $d) = @_; open(my $fh, '>', "$p.tmp") or return 0; print $fh $JSON->encode($d); close $fh; rename "$p.tmp", $p; return 1; }
sub cache_get { my ($n) = @_; return read_json("$CACHE/$n.json"); }
sub cache_put { my ($n, $d) = @_; return write_json("$CACHE/$n.json", $d); }
sub cache_age { my ($n) = @_; my @s = stat("$CACHE/$n.json"); return @s ? time() - $s[9] : 1e9; }
sub logline { my $t = strftime("%H:%M:%S", localtime); print "$t @_\n"; }
sub shq { my ($s) = @_; $s =~ s/'/'\\''/g; return "'$s'"; }
# decoded texts (accents, Hebrew) must be turned back into UTF-8 bytes before %XX encoding
sub urlenc { my ($s) = @_; $s = Encode::encode('UTF-8', $s) if utf8::is_utf8($s); $s =~ s/([^A-Za-z0-9\-_.~])/sprintf("%%%02X", ord($1))/ge; return $s; }
sub tz_str { my ($t) = @_; $t = time() unless defined $t; my $frac = int(($t - int($t)) * 1e6); return strftime("%Y-%m-%dT%H:%M:%S", gmtime(int($t))) . sprintf(".%06dZ", $frac); }
sub is_epoch { my ($s) = @_; return (!defined $s || $s =~ /^1970-01-01T00:00:00/) ? 1 : 0; }

# curl: GET/POST, returns (http_code, body). Headers are a list of strings.
sub http {
    my (%a) = @_;
    # temporary files specific to each process (server and refresher run in parallel)
    my ($fbody, $freq) = ("$CACHE/.http_body.$$", "$CACHE/.http_req.$$");
    my $method = $a{method} || (defined $a{body} ? 'POST' : 'GET');
    my @cmd = ($CURL, '-s', '-S', '--max-time', $a{timeout} || 25, '-o', $fbody, '-w', '%{http_code}',
               '-A', $a{agent} || 'Mozilla/5.0 ipad-dashboard');
    push @cmd, '-H', $_ for @{ $a{headers} || [] };
    push @cmd, '-X', $method if $method ne 'GET';
    if (defined $a{body}) {
        open(my $fh, '>', $freq) or return (0, '');
        print $fh $a{body}; close $fh;
        push @cmd, '--data-binary', "\@$freq";
    }
    push @cmd, $a{url};
    unlink $fbody;
    my $code = `@{[ map { shq($_) } @cmd ]} 2>>$CACHE/curl.err`;
    $code =~ s/\D//g;
    $code = ($code || 0) + 0;       # curl writes "000" without a response: a true string in Perl, hence the conversion to a number
    unlink $freq;
    net_seen() if $code;            # a response, even an HTTP error: the internet works
    open(my $fh, '<', $fbody) or return ($code || 0, '');
    local $/; my $body = <$fh>; close $fh;
    unlink $fbody;
    return ($code || 0, $body // '');
}

# ---------------------------------------------------------------- network status (Wi-Fi icon, top right)
# net_ok is touched on every HTTP response received by any process (Keep, weather, alerts...)
sub net_seen { my $f = "$CACHE/net_ok"; return if utime(undef, undef, $f); if (open(my $fh, '>', $f)) { close $fh; } }
sub net_age { my @s = stat("$CACHE/net_ok"); return @s ? time() - $s[9] : 1e9; }
sub wifi_ip { my $ip = `/usr/sbin/ipconfig getifaddr en0 2>/dev/null`; $ip =~ s/\s+//g; return $ip; }
sub net_status {
    my $ip = wifi_ip();
    my $state = !$ip ? 'off' : net_age() < 150 ? 'ok' : 'nonet';
    return { state => $state };
}
# with no other traffic for 90 s, a small check (at most once a minute)
my $NET_CHECK = 0;
sub net_check {
    return if net_age() < 90 || time() - $NET_CHECK < 60 || !wifi_ip();
    $NET_CHECK = time();
    http(url => 'http://captive.apple.com/hotspot-detect.html', timeout => 6);
}

# ---------------------------------------------------------------- weather (Open-Meteo)
sub refresh_weather {
    my $url = sprintf("https://api.open-meteo.com/v1/forecast?latitude=%s&longitude=%s"
        . "&current=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m,is_day"
        . "&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max,sunrise,sunset,wind_speed_10m_max"
        . "&hourly=temperature_2m,weather_code,precipitation_probability,is_day&forecast_hours=24"
        . "&forecast_days=8&timezone=auto", $CFG->{lat}, $CFG->{lon});
    my ($code, $body) = http(url => $url);
    my $d = $code == 200 ? eval { $JSON->decode($body) } : undef;
    if ($d) { cache_put('weather', $d); logline("weather ok"); } else { logline("weather failed HTTP $code"); }
}

# ---------------------------------------------------------------- Shabbat and holidays (Hebcal, free, no account)
# Times computed for the weather location. Candle lighting: 40 min before sunset in Jerusalem, 20 elsewhere in Israel, 18 otherwise.
sub candle_minutes {
    my ($lat, $lon) = ($CFG->{lat} // 0, $CFG->{lon} // 0);
    return 40 if $lat > 31.70 && $lat < 31.88 && $lon > 35.10 && $lon < 35.32;
    return 20 if $lat > 29.4 && $lat < 33.4 && $lon > 34.2 && $lon < 35.95;
    return 18;
}
sub refresh_shabbat {
    return unless defined $CFG->{lat} && defined $CFG->{lon};
    my $w = cache_get('weather') || {};
    my $tz = $w->{timezone} || 'Asia/Jerusalem';
    my $url = sprintf("https://www.hebcal.com/shabbat?cfg=json&geo=pos&latitude=%.4f&longitude=%.4f&tzid=%s&M=on&b=%d&lg=s",
                      $CFG->{lat}, $CFG->{lon}, urlenc($tz), candle_minutes());
    my ($code, $body) = http(url => $url);
    my $d = $code == 200 ? eval { $JSON->decode($body) } : undef;
    if ($d && ref $d->{items} eq 'ARRAY') {
        my @new = map { { category => $_->{category} // '', date => $_->{date} // '', title => $_->{title} // '',
                          yomtov => jbool($_->{yomtov}) } } @{ $d->{items} };
        # keep the items of the last 3 days already known (Friday's candle lighting, queried on Saturday, is no longer there)
        my $old = cache_get('shabbat') || {};
        my $limit = strftime('%Y-%m-%d', localtime(time() - 3 * 86400));
        my %seen = map { ("$_->{category}|$_->{date}" => 1) } @new;
        push @new, grep { !$seen{"$_->{category}|$_->{date}"} && substr($_->{date}, 0, 10) ge $limit } @{ $old->{items} || [] };
        cache_put('shabbat', { items => [ sort { $a->{date} cmp $b->{date} } @new ] });
        logline("shabbat ok");
    } else { logline("shabbat failed HTTP $code"); }
}
sub hm { my ($d) = @_; return ($d // '') =~ /T(\d\d:\d\d)/ ? $1 : ''; }
# name of the day that begins: parasha on a Saturday, otherwise the holiday (Yom Tov), otherwise "Chabbat"
sub shabbat_label {
    my ($items, $day) = @_;
    my ($p) = grep { $_->{category} eq 'parashat' && substr($_->{date}, 0, 10) eq $day } @$items;
    return $p->{title} =~ s/^Parash(ah|a|at)\s+/Parashat /r if $p;
    my ($h) = grep { $_->{category} eq 'holiday' && substr($_->{date}, 0, 10) eq $day && $_->{yomtov} } @$items;
    return $h ? $h->{title} : 'Shabbat';
}
# Shabbat and holidays mode: active from candle lighting to havdalah (automatic), or forced until the next end,
# or disabled. Returns { active, title, label, havdalah, havdalah_day, force }.
sub shabbat_state {
    my $mode = $CFG->{shabbat_mode} || 'auto';
    my $now = strftime('%Y-%m-%dT%H:%M', localtime);
    my @it = @{ (cache_get('shabbat') || {})->{items} || [] };
    my ($start) = reverse grep { $_->{category} eq 'candles' && substr($_->{date}, 0, 16) le $now } @it;
    # the end that follows THIS candle lighting (on a Tuesday, last Friday's lighting has already had its havdalah)
    my ($end) = $start ? grep { $_->{category} eq 'havdalah' && $_->{date} gt $start->{date} } @it : ();
    my $auto = $start && $end && substr($end->{date}, 0, 16) gt $now ? 1 : 0;
    ($end) = grep { $_->{category} eq 'havdalah' && substr($_->{date}, 0, 16) gt $now } @it unless $auto;
    my $force = ($CFG->{shabbat_force_until} // '') gt $now ? 1 : 0;
    my $active = $mode eq 'off' ? 0 : ($force || ($mode eq 'auto' && $auto)) ? 1 : 0;
    my $today = substr($now, 0, 10);
    # day whose name is shown: the one that begins (Friday evening -> Saturday); outside Shabbat (forced mode), the one of the next end
    my $day = !$auto && $end ? substr($end->{date}, 0, 10)
            : $start ? strftime('%Y-%m-%d', localtime(time() + (substr($start->{date}, 0, 10) eq $today ? 86400 : 0))) : $today;
    my $label = shabbat_label(\@it, $day);
    my $holiday = $label !~ /^(Parashat|Shabbat)/ ? 1 : 0;
    my @days = qw(Sunday Monday Tuesday Wednesday Thursday Friday Saturday);
    my $hday = '';
    if ($end && $end->{date} =~ /^(\d+)-(\d+)-(\d+)/) { my @t = localtime(POSIX::mktime(0, 0, 12, $3, $2 - 1, $1 - 1900)); $hday = $days[ $t[6] ]; }
    return { active => jbool($active), force => jbool($force), mode => $mode,
             title => $holiday ? 'Chag Sameach' : 'Shabbat Shalom', label => $label,
             havdalah => $end ? hm($end->{date}) : '', havdalah_day => $hday };
}

# next candle lighting and next end, for the settings
sub shabbat_next {
    my $now = strftime('%Y-%m-%dT%H:%M', localtime);
    my @it = @{ (cache_get('shabbat') || {})->{items} || [] };
    my ($c) = grep { $_->{category} eq 'candles' && substr($_->{date}, 0, 16) gt $now } @it;
    my ($h) = grep { $_->{category} eq 'havdalah' && substr($_->{date}, 0, 16) gt $now } @it;
    return { candles => $c ? substr($c->{date}, 0, 10) . ' ' . hm($c->{date}) : '', havdalah => $h ? substr($h->{date}, 0, 10) . ' ' . hm($h->{date}) : '' };
}

# Holidays and special days in the next 7 days (from Hebcal), for the forecast corner
sub events_view {
    my $today = strftime('%Y-%m-%d', localtime);
    my $limit = strftime('%Y-%m-%d', localtime(time() + 7 * 86400));
    my (%seen, @ev);
    for my $it (@{ (cache_get('shabbat') || {})->{items} || [] }) {
        next unless $it->{category} eq 'holiday' || $it->{category} eq 'roshchodesh';
        my $day = substr($it->{date}, 0, 10);
        next if $day lt $today || $day gt $limit;
        (my $t = $it->{title}) =~ s/\s*:.*$//;        # "Chanukah: 3 Candles" -> "Chanukah"
        next if $seen{$t}++;
        push @ev, { date => $day, title => $t, yomtov => jbool($it->{yomtov}) };
    }
    return { events => \@ev };
}

# Content of the bottom band: Shabbat (on the candle-lighting day, then until havdalah), otherwise the hourly weather.
sub band_view {
    my $mode = $CFG->{band} || 'auto';
    return { mode => 'news' } if $mode eq 'news';
    my @lt = localtime;
    my ($today, $now) = (strftime('%Y-%m-%d', @lt), strftime('%H:%M', @lt));
    my $s = $mode eq 'auto' ? cache_get('shabbat') : undef;
    if ($s) {
        my @it = @{ $s->{items} || [] };
        my ($c) = grep { $_->{category} eq 'candles' && substr($_->{date}, 0, 10) eq $today } @it;
        if ($c) {
            my $next = strftime('%Y-%m-%d', localtime(time() + 86400));
            my ($h) = grep { $_->{category} eq 'havdalah' && $_->{date} gt $c->{date} } @it;
            return { mode => 'shabbat', phase => ($now lt hm($c->{date}) ? 'entry' : 'during'), label => shabbat_label(\@it, $next),
                     candles => hm($c->{date}), havdalah => $h ? hm($h->{date}) : '' };
        }
        my ($h) = grep { $_->{category} eq 'havdalah' && substr($_->{date}, 0, 10) eq $today && $now lt hm($_->{date}) } @it;
        return { mode => 'shabbat', phase => 'during', label => shabbat_label(\@it, $today), havdalah => hm($h->{date}) } if $h;
    }
    my $w = cache_get('weather');
    my $hr = $w ? $w->{hourly} : undef;
    return { mode => 'none' } unless ref $hr eq 'HASH' && ref $hr->{time} eq 'ARRAY';
    my $cur = strftime('%Y-%m-%dT%H:00', @lt);
    my @out;
    for my $i (0 .. $#{ $hr->{time} }) {
        next if $hr->{time}[$i] lt $cur;
        push @out, { h => substr($hr->{time}[$i], 11, 2) + 0, t => int(($hr->{temperature_2m}[$i] // 0) + ($hr->{temperature_2m}[$i] < 0 ? -0.5 : 0.5)),
                     code => $hr->{weather_code}[$i], p => $hr->{precipitation_probability}[$i] // 0, day => $hr->{is_day}[$i] // 1 };
        last if @out >= 8;
    }
    return { mode => 'hourly', hours => \@out };
}

# ---------------------------------------------------------------- Hebrew date (Hebcal), which changes at sunset
my $HDATE_TRY = 0;
sub refresh_hdate {
    my @lt = localtime;
    my ($today, $now) = (strftime('%Y-%m-%d', @lt), strftime('%H:%M', @lt));
    my $h = cache_get('hdate') || {};
    my $sunset = ($h->{date} // '') eq $today ? $h->{sunset} : undef;
    if (!defined $sunset) {                                   # today's sunset time, from the weather data
        my $w = cache_get('weather') || {};
        my ($i) = grep { ($w->{daily}{time}[$_] // '') eq $today } 0 .. $#{ $w->{daily}{time} || [] };
        $sunset = defined $i && ($w->{daily}{sunset}[$i] // '') =~ /T(\d\d:\d\d)/ ? $1 : '';
    }
    my $after = $sunset ne '' && $now ge $sunset ? 1 : 0;
    return if ($h->{date} // '') eq $today && ($h->{after} // -1) == $after && ($h->{sunset} // '') eq $sunset;
    return if time() - $HDATE_TRY < 300;                      # without internet: one attempt every 5 min
    $HDATE_TRY = time();
    my ($code, $body) = http(url => "https://www.hebcal.com/converter?cfg=json&g2h=1&strict=1&date=$today" . ($after ? '&gs=on' : ''));
    my $d = $code == 200 ? eval { $JSON->decode($body) } : undef;
    return logline("hebrew date failed HTTP $code") unless $d && $d->{hd};
    my $p = $d->{heDateParts} || {};
    cache_put('hdate', { date => $today, after => $after, sunset => $sunset,
                         en => "$d->{hd} $d->{hm} $d->{hy}",
                         he => join(' ', grep { defined && $_ ne '' } $p->{d}, $p->{m}, $p->{y}) });
    logline("hebrew date: $d->{hd} $d->{hm} $d->{hy}" . ($after ? ' (after sunset)' : ''));
}

# ---------------------------------------------------------------- news (RSS)
# Reads an RSS/Atom feed: returns (source name, [titles]) or (undef, error message).
sub fetch_feed {
    my ($url, $max) = @_;
    my ($code, $xml) = http(url => $url);
    return (undef, "HTTP $code") if $code != 200;
    $xml = decode("UTF-8", $xml);
    my ($src) = $xml =~ m{<(?:channel|feed)[^>]*>.*?<title[^>]*>(?:<!\[CDATA\[)?(.*?)(?:\]\]>)?</title>}s;
    $src = $url unless defined $src;
    $src =~ s/\s*[-:|].*$//; $src =~ s/^\s+|\s+$//g;
    my @titles;
    while ($xml =~ m{<(?:item|entry)[^>]*>(.*?)</(?:item|entry)>}sg) {
        my $it = $1;
        my ($title) = $it =~ m{<title[^>]*>(?:<!\[CDATA\[)?(.*?)(?:\]\]>)?</title>}s;
        next unless defined $title;
        $title =~ s/&amp;/&/g; $title =~ s/&quot;/"/g; $title =~ s/&#39;|&apos;/'/g; $title =~ s/&lt;/</g; $title =~ s/&gt;/>/g;
        $title =~ s/<[^>]+>//g; $title =~ s/\s+/ /g; $title =~ s/^\s+|\s+$//g;
        next if $title eq '';
        push @titles, $title;
        last if $max && @titles >= $max;
    }
    return ($src, \@titles);
}

sub refresh_news {
    my @items;
    my $max = $CFG->{news}{max} || 8;
    my @excl = grep { $_ ne '' } map { lc } @{ $CFG->{news}{exclude} || [] };
    for my $feed (@{ $CFG->{rss} || [] }) {
        my ($src, $titles) = fetch_feed($feed->{url}, 0);
        if (!defined $src) { push @items, { source => 'error', title => "$feed->{url} : $titles" }; next; }
        $src = $feed->{name} if defined $feed->{name} && $feed->{name} ne '';
        my $n = 0;
        for my $t (@$titles) {
            my $lt = lc $t;
            next if grep { index($lt, $_) >= 0 } @excl;
            push @items, { source => $src, title => $t };
            last if ++$n >= $max;
        }
    }
    my @good = grep { $_->{source} ne 'error' } @items;
    if (!@good && cache_get('news')) {
        # offline: keep the last known news rather than error messages
        utime undef, undef, "$CACHE/news.json";
        logline("news: no feed reachable, keeping the old cache");
        return;
    }
    cache_put('news', { items => (@good ? \@good : \@items) });
    logline("news ok (" . scalar(@good) . " headlines)");
}

# ---------------------------------------------------------------- settings (/settings)
# Tuya data centers (the app account must be in the same one as the project)
my %TUYA_HOSTS = (eu => 'openapi.tuyaeu.com', weu => 'openapi-weaz.tuyaeu.com', us => 'openapi.tuyaus.com',
                  eus => 'openapi-ueaz.tuyaus.com', cn => 'openapi.tuyacn.com', in => 'openapi.tuyain.com');
sub public_config {
    my $n = $CFG->{kiosk}{night};
    return { city => $CFG->{city}, lat => $CFG->{lat}, lon => $CFG->{lon}, rss => $CFG->{rss},
             city_lang => $CFG->{city_lang} // 'local', city_local => city_local(),
             news => { enabled => jbool($CFG->{news}{enabled}), max => $CFG->{news}{max},
                       speed => $CFG->{news}{speed}, exclude => $CFG->{news}{exclude} },
             keep => { enabled => jbool(keep_enabled()), note_title => $CFG->{keep}{note_title} || 'Shopping',
                       email => $CFG->{keep}{email} || '', show_checked => jbool($CFG->{keep}{show_checked}),
                       allow_add => jbool($CFG->{keep}{allow_add}),
                       catalog => [ map { { name => $_->{name}, on => jbool($_->{on}) } } @{ $CFG->{keep}{catalog} } ],
                       max_chips => $CFG->{keep}{max_chips} + 0 },
             display => { map { $_ => jbool($CFG->{display}{$_}) } qw(clock weather keep tuya gear battery wifi fx) },
             weather => { days => $CFG->{weather}{days} + 0 }, band => $CFG->{band} || 'auto', shabbat => shabbat_state(),
             shabbat_next => shabbat_next(), presence => presence_cfg(), bright => bright_cfg(), clock_format => ($CFG->{clock_format} // '24') . '', alert => { %{ alert_cfg() }, enabled => jbool(alert_cfg()->{enabled}), sound => jbool(alert_cfg()->{sound}),
                                                        state => cache_get('alert') || {} }, clock_font => $CFG->{clock_font} || 'avenir',
             tuya => tuya_settings(),
             kiosk => { enabled => jbool(kiosk_enabled()), screen_on => jbool($CFG->{kiosk}{screen_on}),
                        night => { enabled => jbool($n->{enabled}), from => $n->{from}, to => $n->{to} },
                        state => screen_state() },
             address => (lan_ip() ? "http://" . lan_ip() . ":$PORT" : undef), net_name => net_name() };
}
sub save_settings {
    my ($d) = @_;
    my $raw = read_json("$HERE/config.json") || {};
    if (ref $d->{display} eq 'HASH') {
        $raw->{display} = { map { $_ => jbool($d->{display}{$_}) } qw(clock weather keep tuya gear battery wifi fx) };
    }
    if (ref $d->{weather} eq 'HASH' && ($d->{weather}{days} // '') =~ /^[1-7]$/) { $raw->{weather} = { days => $d->{weather}{days} + 0 }; }
    if (ref $d->{keep} eq 'HASH') {
        $raw->{keep} ||= {};
        $raw->{keep}{show_checked} = jbool($d->{keep}{show_checked}) if exists $d->{keep}{show_checked};
        $raw->{keep}{allow_add}    = jbool($d->{keep}{allow_add})    if exists $d->{keep}{allow_add};
        $raw->{keep}{max_chips} = $d->{keep}{max_chips} + 0 if ($d->{keep}{max_chips} // '') =~ /^\d+$/ && $d->{keep}{max_chips} >= 2 && $d->{keep}{max_chips} <= 16;
        if (ref $d->{keep}{catalog} eq 'ARRAY') {
            my (%seen, @cat);
            for my $e (grep { ref $_ eq 'HASH' } @{ $d->{keep}{catalog} }) {
                my $n = ($e->{name} // '') =~ s/^\s+|\s+$//gr;
                next if $n eq '' || length($n) > 40 || $seen{ knorm($n) }++;
                push @cat, { name => $n, on => jbool($e->{on}) };
                last if @cat >= 60;
            }
            $raw->{keep}{catalog} = \@cat;
        }
    }
    if (ref $d->{kiosk} eq 'HASH') {
        my $k = $d->{kiosk};
        my $ok = sub { my ($t, $def) = @_; return (defined $t && $t =~ /^([01]?\d|2[0-3]):[0-5]\d$/) ? $t : $def; };
        $raw->{kiosk} = { screen_on => jbool($k->{screen_on}),
                          night => { enabled => jbool($k->{night}{enabled}), from => $ok->($k->{night}{from}, '23:00'), to => $ok->($k->{night}{to}, '07:00') } };
        kiosk_set($k->{enabled} ? 1 : 0) if exists $k->{enabled};
    }
    $raw->{city} = $d->{city} if defined $d->{city} && $d->{city} ne '';
    $raw->{band} = $d->{band} if ($d->{band} // '') =~ /^(auto|hourly|news)$/;
    if (ref $d->{bright} eq 'HASH') {
        my $b = $d->{bright};
        $raw->{bright} = { enabled => jbool($b->{enabled}),
                           day => ($b->{day} // '') =~ /^\d+$/ ? $b->{day} + 0 : 80, night => ($b->{night} // '') =~ /^\d+$/ ? $b->{night} + 0 : 30 };
    }
    if (ref $d->{presence} eq 'HASH') {
        my $m = $d->{presence}{minutes} // 5;
        $raw->{presence} = { enabled => jbool($d->{presence}{enabled}), minutes => ($m =~ /^\d+(\.5)?$/ && $m >= 0.5 && $m <= 60 ? $m + 0 : 5) };
    }
    $raw->{net_name} = lc $d->{net_name} if ($d->{net_name} // '') =~ /^[A-Za-z0-9][A-Za-z0-9-]{0,30}$/;
    if (ref $d->{alert} eq 'HASH') {
        my $a = $d->{alert};
        my @z = grep { $_ ne '' } map { s/^\s+|\s+$//gr } @{ ref $a->{zones} eq 'ARRAY' ? $a->{zones} : [] };
        $raw->{alert} = { enabled => jbool($a->{enabled}), sound => jbool($a->{sound}), zones => (@z ? [ @z[0 .. ($#z > 19 ? 19 : $#z)] ] : [$JERUSALEM]),
                          shelter => (($a->{shelter} // '') =~ /^\d+$/ && $a->{shelter} >= 0 && $a->{shelter} <= 600 ? $a->{shelter} + 0 : 90) };
    }
    if (($d->{shabbat_mode} // '') =~ /^(auto|on|off)$/) {
        my $m = $d->{shabbat_mode};
        if ($m eq 'on') {
            # "enable now": until the next end (or 26 h if unknown), then back to automatic
            my $now = strftime('%Y-%m-%dT%H:%M', localtime);
            my ($h) = grep { $_->{category} eq 'havdalah' && substr($_->{date}, 0, 16) gt $now } @{ (cache_get('shabbat') || {})->{items} || [] };
            $raw->{shabbat_force_until} = $h ? substr($h->{date}, 0, 16) : strftime('%Y-%m-%dT%H:%M', localtime(time() + 26 * 3600))
                unless ($raw->{shabbat_force_until} // '') gt $now;
            $raw->{shabbat_mode} = 'auto';
        } else {
            $raw->{shabbat_mode} = $m;
            delete $raw->{shabbat_force_until};
        }
    }
    $raw->{city_lang} = $d->{city_lang} if ($d->{city_lang} // '') =~ /^(local|en)$/;
    $raw->{clock_format} = $d->{clock_format} . '' if ($d->{clock_format} // '') =~ /^(12|24)$/;
    $raw->{clock_font} = $d->{clock_font} if ($d->{clock_font} // '') =~ /^(avenir|rounded|futura|didot|helvetica)$/;
    if (defined $d->{lat} && defined $d->{lon} && $d->{lat} =~ /^-?[\d.]+$/ && $d->{lon} =~ /^-?[\d.]+$/) { $raw->{lat} = $d->{lat} + 0; $raw->{lon} = $d->{lon} + 0; }
    if (ref $d->{rss} eq 'ARRAY') {
        $raw->{rss} = [ map { { name => ($_->{name} // ''), url => $_->{url} } } grep { ref $_ eq 'HASH' && ($_->{url} // '') =~ m{^https?://} } @{ $d->{rss} } ];
    }
    if (ref $d->{news} eq 'HASH') {
        my $n = $d->{news};
        $raw->{news} = { enabled => ($n->{enabled} ? JSON::PP::true : JSON::PP::false),
                         max => (($n->{max} || 8) =~ /^\d+$/ && $n->{max} >= 1 && $n->{max} <= 30 ? $n->{max} + 0 : 8),
                         speed => (($n->{speed} || '') =~ /^(slow|normal|fast)$/ ? $n->{speed} : 'normal'),
                         exclude => [ grep { $_ ne '' } map { s/^\s+|\s+$//gr } @{ ref $n->{exclude} eq 'ARRAY' ? $n->{exclude} : [] } ] };
    }
    my $tuya_changed = 0;
    if (ref $d->{tuya} eq 'HASH') {
        my $n = $d->{tuya};
        my $t = $raw->{tuya} = ref $raw->{tuya} eq 'HASH' ? $raw->{tuya} : {};
        delete @$t{qw(enabled devices)};    # old temporary fields
        my $sig = sub { join "\n", $t->{access_id} // '', $t->{access_secret} // '', $t->{region} || 'eu' };
        my $before = $sig->();
        if (defined $n->{access_id}) {
            my $id = $n->{access_id} =~ s/^\s+|\s+$//gr;
            if ($id eq '') { delete @$t{qw(access_id access_secret)}; } else { $t->{access_id} = $id; }
        }
        $t->{access_secret} = $n->{access_secret} =~ s/^\s+|\s+$//gr if defined $n->{access_secret} && $n->{access_secret} =~ /\S/ && $t->{access_id};
        $t->{region} = $n->{region} if defined $n->{region} && exists $TUYA_HOSTS{ $n->{region} };
        $t->{poll} = $n->{poll} + 0 if ($n->{poll} // '') =~ /^\d+$/ && ($n->{poll} == 0 || ($n->{poll} >= 60 && $n->{poll} <= 3600));
        if (ref $n->{tiles} eq 'HASH') {
            # merge: the settings of a device missing from this list (unplugged...) are kept
            my %tiles = %{ ref $t->{tiles} eq 'HASH' ? $t->{tiles} : {} };
            for my $id (grep { /^\w+:\w+$/ && ref $n->{tiles}{$_} eq 'HASH' } keys %{ $n->{tiles} }) {
                my $o = $n->{tiles}{$id};
                my $name = ($o->{name} // '') =~ s/^\s+|\s+$//gr;
                my %e; $e{hide} = JSON::PP::true if $o->{hide}; $e{name} = $name if $name ne '';
                $e{timer} = jbool($o->{timer}) if exists $o->{timer};
                if (%e) { $tiles{$id} = \%e; } else { delete $tiles{$id}; }
            }
            $t->{tiles} = \%tiles;
        }
        $t->{indoor} = $n->{indoor} if defined $n->{indoor} && $n->{indoor} =~ /^(none|\w*)$/;
        delete $t->{indoor} if defined $t->{indoor} && $t->{indoor} eq '';
        $t->{indoor_hum} = jbool($n->{indoor_hum}) if exists $n->{indoor_hum};
        if (ref $n->{groups} eq 'ARRAY') {
            my @g;
            for my $e (grep { ref $_ eq 'HASH' } @{ $n->{groups} }) {
                my $name = ($e->{name} // '') =~ s/^\s+|\s+$//gr;
                my @ids = grep { /^\w+:\w+$/ } @{ ref $e->{ids} eq 'ARRAY' ? $e->{ids} : [] };
                next if $name eq '' || !@ids;
                push @g, { name => substr($name, 0, 40), action => (($e->{action} // '') eq 'on' ? 'on' : 'off'), ids => [ @ids[0 .. ($#ids > 39 ? 39 : $#ids)] ] };
                last if @g >= 8;
            }
            $t->{groups} = \@g;
        }
        $tuya_changed = $before ne $sig->();
    }
    if (ref $d->{keep} eq 'HASH' && defined $d->{keep}{note_title} && $d->{keep}{note_title} ne '') { $raw->{keep} ||= {}; $raw->{keep}{note_title} = $d->{keep}{note_title}; }
    my $old = $CFG;
    write_json("$HERE/config.json", $raw) or return { error => 'could not write the file' };
    # only clear the caches affected by a change
    unlink "$CACHE/news.json"    if $JSON->encode([$old->{rss}, $old->{news}]) ne $JSON->encode([$raw->{rss} // $old->{rss}, $raw->{news} // $old->{news}]);
    unlink "$CACHE/weather.json", "$CACHE/shabbat.json" if ($old->{lat} // '') ne ($raw->{lat} // '') || ($old->{lon} // '') ne ($raw->{lon} // '');
    unlink "$CACHE/keep.json"    if ($old->{keep}{note_title} // '') ne ($raw->{keep}{note_title} // '');
    unlink "$CACHE/tuya.json", "$CACHE/tuya_token.json" if $tuya_changed;
    load_config();
    write_screen_state();
    logline("settings saved");
    return { ok => JSON::PP::true, config => public_config() };
}
# one-off actions from the settings page
sub do_action {
    my ($a) = @_;
    if ($a eq 'reload')  { write_json("$CACHE/reload.json", { at => int(time()) }); return { ok => JSON::PP::true, message => "The iPad's screen will reload." }; }
    if ($a eq 'restart') { system("(sleep 2; launchctl unload /Library/LaunchDaemons/com.dashboard.server.plist; launchctl load /Library/LaunchDaemons/com.dashboard.server.plist) >/dev/null 2>&1 &");
                           return { ok => JSON::PP::true, message => 'The server is restarting, the page will be unavailable for a few seconds.' }; }
    # caches are "aged" instead of deleted: without internet, the old data stays on screen
    if ($a eq 'sync')    { utime 0, 0, grep { -e } map { "$CACHE/$_.json" } qw(news weather keep tuya shabbat); return { ok => JSON::PP::true, message => 'Data refresh started.' }; }
    # lock / wake the screen: Activator simulates the iPad's top button (in the background, after the response)
    my $act = q{cd /tmp; m=$(su mobile -c "activator current-mode" 2>/dev/null | tail -1)};
    return alert_test($1) if $a =~ /^alert_test_(early|alarm|end)$/;
    if ($a eq 'lock') {
        system(qq{(sleep 1; $act; [ "\$m" != lockscreen ] && su mobile -c "activator send libactivator.system.sleepbutton") >/dev/null 2>&1 &});
        logline("lock requested");
        return { ok => JSON::PP::true, message => "The iPad is locking." };
    }
    if ($a eq 'wake') {
        system(qq{(sleep 1; $act; if [ "\$m" = lockscreen ]; then su mobile -c "activator send libactivator.system.sleepbutton"; sleep 2; su mobile -c "activator send libactivator.lockscreen.dismiss"; fi) >/dev/null 2>&1 &});
        logline("reveil demande");
        return { ok => JSON::PP::true, message => "The iPad's screen is turning back on." };
    }
    # receive a computer's screen: opens the Screen app (send-screen.sh / send-screen.bat call it before sending)
    # page shown on the iPad's screen: the home board (home) or the Tuya board (board)
    if ($a eq 'page_board' || $a eq 'page_home') {
        my $pg = $a eq 'page_board' ? 'board' : 'home';
        cache_put('screen_page', { page => $pg, at => int(time()) });
        logline("screen: page $pg");
        return { ok => JSON::PP::true, page => $pg };
    }
    if ($a eq 'screen') {
        system(qq{(cd /tmp; m=\$(su mobile -c "activator current-mode" 2>/dev/null | tail -1); if [ "\$m" = lockscreen ]; then su mobile -c "activator send libactivator.system.sleepbutton"; sleep 1; su mobile -c "activator send libactivator.lockscreen.dismiss"; sleep 1; fi; open net.dashboard.screen) >/dev/null 2>&1 &});
        logline("screen: Screen app requested");
        return { ok => JSON::PP::true, message => "The iPad is waiting for a picture: computer on port 5000, phone (Larix) on rtmp://dashboard.local/live/screen." };
    }
    return { error => 'unknown action' };
}
# screen state read by the kiosk-mode script (kiosk-boot.sh)
sub write_screen_state {
    my $s = screen_state();
    my $f = "$CACHE/kiosk_screen";
    my $cur = ''; if (open(my $fh, '<', $f)) { $cur = <$fh> // ''; close $fh; chomp $cur; }
    return if $cur eq $s;
    if (open(my $fh, '>', "$f.tmp")) { print $fh "$s\n"; close $fh; rename "$f.tmp", $f; }
    logline("screen -> $s");
}
sub geocode {
    my ($q) = @_;
    # search typed in Hebrew: query in Hebrew (in English, the service does not find it)
    my $lang = $q =~ /[\x{0590}-\x{05FF}]/ ? 'he' : 'en';
    my ($code, $body) = http(url => "https://geocoding-api.open-meteo.com/v1/search?name=" . urlenc($q) . "&count=6&language=$lang&format=json");
    my $d = $code == 200 ? eval { $JSON->decode($body) } : undef;
    return { error => "geocodage HTTP $code" } unless $d;
    return { results => [ map { { name => $_->{name}, region => ($_->{admin1} // ''), country => ($_->{country} // ''), lat => $_->{latitude}, lon => $_->{longitude} } } @{ $d->{results} || [] } ] };
}

# Place name in the country's language (settings option): looked up once per place, kept in cache/cityname.json.
# 1) the saved name, in English, gives the country (result closest to the coordinates);
# 2) the same name in the country's language (closest result). Nothing found: keep the saved name.
my %COUNTRY_LANG = (IL => 'he', FR => 'fr', BE => 'fr', CH => 'fr', LU => 'fr', MC => 'fr', CA => 'fr', US => 'en', GB => 'en', IE => 'en',
                    AU => 'en', NZ => 'en', ES => 'es', MX => 'es', AR => 'es', DE => 'de', AT => 'de', IT => 'it', PT => 'pt', BR => 'pt',
                    NL => 'nl', RU => 'ru', UA => 'uk', GR => 'el', TR => 'tr', MA => 'ar', TN => 'ar', DZ => 'ar', EG => 'ar', AE => 'ar',
                    JP => 'ja', CN => 'zh', TH => 'th', PL => 'pl', CZ => 'cs', HU => 'hu', RO => 'ro', SE => 'sv', NO => 'nb', DK => 'da', FI => 'fi');
sub city_key { return join '|', $CFG->{city} // '', $CFG->{lat} // '', $CFG->{lon} // ''; }
sub geo_near {
    my ($name, $lang, $max_km) = @_;
    my ($code, $body) = http(url => "https://geocoding-api.open-meteo.com/v1/search?name=" . urlenc($name) . "&count=10&language=$lang&format=json", timeout => 12);
    return (undef, $code) unless $code == 200;
    my $d = eval { $JSON->decode($body) } || {};
    my ($best, $bd);
    for my $r (@{ $d->{results} || [] }) {
        my $km = sqrt((($r->{latitude} - $CFG->{lat}) * 111) ** 2 + (($r->{longitude} - $CFG->{lon}) * 111 * cos($CFG->{lat} * 3.14159 / 180)) ** 2);
        ($best, $bd) = ($r, $km) if $km <= $max_km && (!defined $bd || $km < $bd);
    }
    return ($best, $code);
}
sub refresh_cityname {
    return unless defined $CFG->{city} && defined $CFG->{lat} && defined $CFG->{lon};
    my $c = cache_get('cityname') || {};
    my $key = city_key();
    return if ($c->{key} // '') eq $key && ($c->{done} || time() - ($c->{tried} // 0) < 600);
    my $name = $CFG->{city};
    my ($r, $code) = geo_near($name, $name =~ /[\x{0590}-\x{05FF}]/ ? 'he' : 'en', 30);
    if (!$code) { cache_put('cityname', { key => $key, tried => time() }); return; }       # no internet: will retry
    my $cc = $r ? uc($r->{country_code} // '') : '';
    my $lang = $COUNTRY_LANG{$cc} // '';
    my $local = '';
    if ($lang && $lang ne 'en') {
        my ($l, $code2) = geo_near($name, $lang, 5);
        if (!$code2) { cache_put('cityname', { key => $key, tried => time() }); return; }
        $local = $l->{name} // '' if $l;
    }
    cache_put('cityname', { key => $key, local => $local, country => $cc, lang => $lang, done => JSON::PP::true, tried => time() });
    logline("place name: " . ($local ne '' ? "found ($lang)" : "no local name ($cc)"));
}
# name shown on the dashboard
sub city_display {
    return $CFG->{city} if ($CFG->{city_lang} // 'local') ne 'local';
    my $c = cache_get('cityname') || {};
    return ($c->{key} // '') eq city_key() && ($c->{local} // '') ne '' ? $c->{local} : $CFG->{city};
}
sub city_local { my $c = cache_get('cityname') || {}; return ($c->{key} // '') eq city_key() ? ($c->{local} // '') : ''; }

# Location for the weather ("Me localiser" button in the settings):
# - with lat/lon (position given by the device): place name through OpenStreetMap (Nominatim);
# - without: approximate position of the internet connection (ipwho.is, then ipapi.co as a fallback).
sub locate {
    my ($lat, $lon) = @_;
    if (defined $lat && defined $lon && $lat =~ /^-?\d+(\.\d+)?$/ && $lon =~ /^-?\d+(\.\d+)?$/) {
        my ($code, $body) = http(url => sprintf("https://nominatim.openstreetmap.org/reverse?format=jsonv2&zoom=14&accept-language=en&lat=%.5f&lon=%.5f", $lat, $lon),
                                 agent => 'ipad-dashboard/1.0 (personal dashboard)');
        my $d = $code == 200 ? eval { $JSON->decode($body) } : undef;
        my $a = ($d && ref $d->{address} eq 'HASH') ? $d->{address} : {};
        my $name = $a->{suburb} // $a->{neighbourhood} // $a->{quarter} // $a->{city} // $a->{town} // $a->{village} // $a->{municipality};
        my $region = $a->{city} // $a->{town} // $a->{state} // '';
        $region = $a->{state} // '' if defined $name && $region eq $name;
        return { results => [ { name => $name // sprintf('%.3f, %.3f', $lat, $lon), region => $region, country => $a->{country} // '',
                                lat => $lat + 0, lon => $lon + 0, source => 'device' } ] };
    }
    for my $try (['https://ipwho.is/?lang=en', sub { my $d = shift; $d->{success} ? ($d->{city}, $d->{region}, $d->{country}, $d->{latitude}, $d->{longitude}) : () }],
                 ['https://ipapi.co/json/',     sub { my $d = shift; defined $d->{latitude} ? ($d->{city}, $d->{region}, $d->{country_name}, $d->{latitude}, $d->{longitude}) : () }]) {
        my ($code, $body) = http(url => $try->[0], timeout => 15);
        my $d = $code == 200 ? eval { $JSON->decode($body) } : undef;
        my @r = $d ? $try->[1]->($d) : ();
        next unless @r && defined $r[3];
        return { results => [ { name => $r[0] // '?', region => $r[1] // '', country => $r[2] // '', lat => $r[3] + 0, lon => $r[4] + 0, source => 'ip' } ] };
    }
    return { error => 'location not found (no internet?)' };
}

# ---------------------------------------------------------------- Google Keep
# OAuth token obtained from the master token (same mechanism as gkeepapi / gpsoauth).
my $KEEP_SCOPES = 'oauth2:https://www.googleapis.com/auth/memento https://www.googleapis.com/auth/reminders';
sub keep_cfg { return $CFG->{keep} || {} }
sub keep_enabled { return keep_cfg()->{enabled} && keep_cfg()->{master_token} ? 1 : 0 }

sub keep_oauth {
    my $k = keep_cfg();
    my %f = (accountType => 'HOSTED_OR_GOOGLE', Email => $k->{email}, has_permission => 1,
             EncryptedPasswd => $k->{master_token}, service => $KEEP_SCOPES, source => 'android',
             androidId => $k->{device_id} || 'ipad3dashboard01', app => 'com.google.android.keep',
             client_sig => '38918a453d07199354f8b19af05ec6562ced5788', device_country => 'us',
             operator_country => 'us', lang => 'en', sdk_version => 17);
    my $body = join('&', map { urlenc($_) . '=' . urlenc($f{$_}) } sort keys %f);
    my ($code, $res) = http(url => 'https://android.clients.google.com/auth', body => $body, agent => 'GoogleAuth/1.4',
                            headers => ['Content-type: application/x-www-form-urlencoded']);
    my %r = map { my ($a, $b) = split /=/, $_, 2; ($a, $b // '') } grep { /=/ } split /\n/, $res;
    if ($r{Auth}) { cache_put('keep_token', { auth => $r{Auth}, at => time() }); return $r{Auth}; }
    logline("keep oauth failed HTTP $code: " . ($r{Error} || substr($res, 0, 120)));
    return undef;
}
sub keep_token { my $t = cache_get('keep_token'); return ($t && $t->{auth} && time() - $t->{at} < 3000) ? $t->{auth} : keep_oauth(); }

my $KEEP_SESSION = sprintf("s--%d--%d", int(time() * 1000), 1000000000 + int(rand(8999999999)));
# Sends modified nodes and fetches the changes since the known version.
sub keep_changes {
    my ($nodes, $target) = @_;
    my $token = keep_token() or return undef;
    my $req = { nodes => $nodes || [], clientTimestamp => tz_str(),
                requestHeader => { clientSessionId => $KEEP_SESSION, clientPlatform => 'ANDROID',
                                   clientVersion => { major => '9', minor => '9', build => '9', revision => '9' },
                                   capabilities => [ map { { type => $_ } } qw(NC PI LB AN SH DR TR IN SNB MI CO) ] } };
    $req->{targetVersion} = $target if defined $target;
    for my $try (1, 2) {
        my ($code, $body) = http(url => 'https://www.googleapis.com/notes/v1/changes', body => $JSON->encode($req),
                                 agent => 'x-gkeepapi/0.14.2 (https://github.com/kiwiz/gkeepapi)', timeout => 40,
                                 headers => ["Authorization: OAuth $token", 'Content-Type: application/json']);
        my $d = eval { $JSON->decode($body) };
        if ($d && !$d->{error}) { return $d; }
        my $err = $d && $d->{error} ? $d->{error}{code} : $code;
        logline("keep changes failed $err");
        last unless $err == 401 && $try == 1;
        $token = keep_oauth() or last;
    }
    return undef;
}

# Local state: every known node (id -> raw node) + version. Rebuilt from scratch if missing.
sub keep_state { return cache_get('keep_nodes') || { version => undef, nodes => {} } }
# The server (check/add) and the refresher both sync Keep: a lock keeps them from colliding.
sub keep_sync {
    my ($dirty) = @_;
    open(my $lock, '>', "$CACHE/.keep.lock") or return undef;
    flock($lock, LOCK_EX) or return undef;
    my $st = keep_sync_locked($dirty);
    close $lock;
    return $st;
}
sub keep_sync_locked {
    my ($dirty) = @_;
    my $st = keep_state();
    my $sent = 0;
    while (1) {
        my $ch = keep_changes($sent++ ? [] : ($dirty || []), $st->{version}) or return undef;
        if ($ch->{forceFullResync}) { $st = { version => undef, nodes => {} }; next; }
        for my $n (@{ $ch->{nodes} || [] }) {
            if (exists $n->{parentId}) { $st->{nodes}{ $n->{id} } = $n; } else { delete $st->{nodes}{ $n->{id} }; }
        }
        $st->{version} = $ch->{toVersion};
        last unless $ch->{truncated};
    }
    cache_put('keep_nodes', $st);
    return $st;
}
sub keep_find_list {
    my ($st) = @_;
    my $want = lc(keep_cfg()->{note_title} || 'Shopping');
    for my $n (values %{ $st->{nodes} }) {
        next unless ($n->{type} || '') eq 'LIST' && lc($n->{title} || '') eq $want;
        next unless is_epoch($n->{timestamps}{trashed}) && is_epoch($n->{timestamps}{deleted});
        return $n;
    }
    return undef;
}
sub keep_view {
    my ($st) = @_;
    return { configured => JSON::PP::false, items => [] } unless keep_enabled();
    return { configured => JSON::PP::true, error => 'sync failed', items => [] } unless $st;
    my $list = keep_find_list($st) or return { configured => JSON::PP::true, error => "note not found: " . keep_cfg()->{note_title}, items => [] };
    my @items = grep { ($_->{type} || '') eq 'LIST_ITEM' && ($_->{parentId} || '') eq $list->{id} && is_epoch($_->{timestamps}{deleted}) } values %{ $st->{nodes} };
    @items = sort { ($b->{sortValue} || 0) <=> ($a->{sortValue} || 0) } @items;
    my @out = map { { id => $_->{id}, text => $_->{text} // '', checked => ($_->{checked} ? JSON::PP::true : JSON::PP::false) } } @items;
    @out = (grep { !$_->{checked} } @out), (grep { $_->{checked} } @out);
    # a quick item is "lit" if it is in the Keep note, unchecked; its quantity is read too ("Lait x2")
    my %want = map { my ($b, $q) = kqty($_->{text}); (knorm($b) => $q) } grep { !$_->{checked} } @out;
    # only the first N active items get a button; an item beyond that which is in the list goes to "also in the list"
    my @cat = grep { $_->{on} } @{ keep_cfg()->{catalog} || [] };
    my $max = keep_cfg()->{max_chips} || 8;
    splice(@cat, $max) if @cat > $max;
    my %incat = map { (knorm($_->{name}) => 1) } @cat;
    my @chips = map { my $q = $want{ knorm($_->{name}) }; { name => $_->{name}, on => jbool($q), qty => ($q || 0) + 0, img => keep_icon($_->{name}) } } @cat;
    my @others = map { my ($b, $q) = kqty($_->{text}); { id => $_->{id}, text => $b, qty => $q, img => keep_icon($b) } }
                 grep { !$_->{checked} && !$incat{ knorm((kqty($_->{text}))[0]) } } @out;
    return { configured => JSON::PP::true, title => $list->{title}, items => \@out, chips => \@chips, others => \@others };
}
# Tap on a quick item: missing -> added; present -> checked (removed from the list); already checked -> unchecked.
# Quantities written in the Keep text: "Lait \x{d7}2". What the other phone types is recognised too:
# "2 lait", "2x lait", "lait x2", "lait x 2", "lait *2", "lait (2)". Returns (name, quantity).
sub kqty {
    my $t = $_[0] // ''; $t =~ s/^\s+|\s+$//g;
    if ($t =~ /^(\d{1,2})(?:\s*[x\x{d7}*]\s*|\s+)(\D.*)$/i)                      { return ($2, $1 > 0 ? $1 + 0 : 1); }
    if ($t =~ /^(.*?\S)\s*(?:[x\x{d7}*]\s*(\d{1,2})|\((\d{1,2})\))$/i)          { my $q = $2 // $3; return ($1, $q > 0 ? $q + 0 : 1); }
    return ($t, 1);
}
# Icon (Twemoji, CC-BY 4.0 licence) of an item: www/img/tw/icons.txt maps keywords to images.
# A keyword is searched at the start of a word of the name ("oeufs", "Tomates cerises"...), in file order.
my @ICONS;
sub keep_icon {
    my ($name) = @_;
    if (!@ICONS && open(my $fh, '<:encoding(UTF-8)', "$WWW/img/tw/icons.txt")) {
        local $/ = "\n";                                   # handle() reads HTTP with $/ = "\r\n"
        while (my $l = <$fh>) { next if $l =~ /^\s*#/ || $l !~ /\|/; chomp $l; my ($k, $f) = split /\|/, $l; push @ICONS, [ knorm($k), $f ] if $f && -e "$WWW/img/tw/$f.png"; }
        close $fh;
    }
    my $n = knorm($name);
    for (@ICONS) { return $_->[1] if $n =~ /(?:^|[\s'-])\Q$_->[0]\E/; }
    return '';
}
sub kfmt { my ($b, $q) = @_; return $q > 1 ? "$b \x{d7}$q" : $b; }
# Modifies a Keep item (text, checked) and returns the new view.
sub keep_update {
    my ($id, %ch) = @_;
    my $st = keep_state();
    my $n = $st->{nodes}{$id} or return { error => 'unknown item' };
    my %m = (%$n, %ch);
    $m{timestamps} = { %{ $n->{timestamps} }, updated => tz_str(), userEdited => tz_str() };
    my $r = keep_sync([ \%m ]);
    my $v = keep_view($r); cache_put('keep', $v); return $v;
}
# Item button: delta +1 (tap) or -1 (small "-"). Missing: added (1). Present: changes the quantity;
# at 0, the item is checked (removed from the list). Already checked: unchecked with quantity 1.
sub keep_chip {
    my (%a) = @_;
    # delta = total of the taps made on screen since the last send (+3, -2...), capped at +/-20
    my $d = int($a{delta} // 1); $d = 1 if $d == 0 && !defined $a{delta}; $d = $d > 20 ? 20 : $d < -20 ? -20 : $d;
    return keep_view(keep_state()) if $d == 0;
    my $st = keep_state();
    my $list = keep_find_list($st) or return { error => 'note not found' };
    my @items = grep { ($_->{type} || '') eq 'LIST_ITEM' && ($_->{parentId} || '') eq $list->{id}
                       && is_epoch($_->{timestamps}{deleted}) } values %{ $st->{nodes} };
    my @same;
    if (defined $a{id} && $a{id} ne '') { @same = grep { $_->{id} eq $a{id} } @items; }
    else {
        my $n = knorm($a{name});
        return { error => 'empty item' } if $n eq '';
        @same = grep { knorm((kqty($_->{text}))[0]) eq $n } @items;
    }
    my ($open) = grep { !$_->{checked} } @same;
    if ($open) {
        my ($b, $q) = kqty($open->{text});
        my $nq = $q + $d;
        return keep_update($open->{id}, checked => JSON::PP::true, text => $b) if $nq < 1;
        return keep_update($open->{id}, text => kfmt($b, $nq > 99 ? 99 : $nq));
    }
    return keep_view($st) if $d < 0;
    return keep_update($same[0]{id}, checked => JSON::PP::false, text => kfmt((kqty($same[0]{text}))[0], $d)) if @same;
    return defined $a{name} ? keep_add(kfmt($a{name}, $d)) : { error => 'unknown item' };
}
sub refresh_keep {
    return unless keep_enabled();
    my $st = keep_sync();
    if (!$st && -e "$CACHE/keep_nodes.json") {
        # offline: show the last known list rather than an error
        cache_put('keep', { %{ keep_view(keep_state()) }, offline => JSON::PP::true });
        logline("keep: sync failed, keeping the last known list");
        return;
    }
    cache_put('keep', keep_view($st));
    logline($st ? "keep ok (" . scalar(keys %{ $st->{nodes} }) . " nodes)" : "keep failed");
}
sub keep_toggle {
    my ($id) = @_;
    my $st = keep_state();
    my $n = $st->{nodes}{$id} or return { error => 'unknown item' };
    my %m = %$n; $m{checked} = $n->{checked} ? JSON::PP::false : JSON::PP::true;
    $m{timestamps} = { %{ $n->{timestamps} }, updated => tz_str(), userEdited => tz_str() };
    my $r = keep_sync([ \%m ]);
    my $v = keep_view($r); cache_put('keep', $v); return $v;
}
sub keep_add {
    my ($text) = @_;
    my $st = keep_state();
    my $list = keep_find_list($st) or return { error => 'note not found' };
    my $max = 0;
    for (values %{ $st->{nodes} }) { $max = $_->{sortValue} if ($_->{parentId} || '') eq $list->{id} && ($_->{sortValue} || 0) > $max; }
    my $now = tz_str();
    my $node = { id => sprintf("%x.%016x", int(time() * 1000), int(rand(0xffffffff)) << 32 | int(rand(0xffffffff))),
                 kind => 'notes#node', type => 'LIST_ITEM', parentId => $list->{id}, parentServerId => $list->{serverId},
                 superListItemId => undef, sortValue => $max + 10000, text => $text, checked => JSON::PP::false,
                 timestamps => { kind => 'notes#timestamps', created => $now, updated => $now, userEdited => $now,
                                 deleted => tz_str(0), trashed => tz_str(0) },
                 nodeSettings => { newListItemPlacement => 'BOTTOM', checkedListItemsPolicy => 'GRAVEYARD', graveyardState => 'EXPANDED' },
                 annotationsGroup => { kind => 'notes#annotationsGroup' } };
    my $r = keep_sync([ $node ]);
    my $v = keep_view($r); cache_put('keep', $v); return $v;
}

# ---------------------------------------------------------------- Tuya (cloud API, free iot.tuya.com project)
# "New version" signature: HMAC-SHA256(secret, client_id + token + t + string), upper case,
# string = METHOD \n sha256(body) \n (signed headers: none) \n path?sorted query.
my %TUYA_ERR = (1001 => "invalid Access Secret", 1004 => "signature refused: check the Access ID and the Access Secret",
                1013 => "the iPad's clock is wrong", 1106 => "access denied: app account not linked to the project?",
                1100 => 'parameters refused', 2008 => 'command not supported by this device',
                2009 => 'device offline',
                28841002 => "IoT Core free trial expired: extend it on iot.tuya.com (Cloud > Cloud Services > IoT Core)",
                28841105 => "project not authorised: missing API service or expired trial on iot.tuya.com",
                28841107 => "wrong data center: change it in the settings");
# boolean codes that turn something on/off (plugs, multi-gang switches, lamps, fans, air conditioners)
my $TUYA_SWITCH = qr/^(switch|switch_\d+|switch_led(_\d+)?|switch_on|switch_usb\d*|power|led_switch)$/;
sub tuya_cfg { return $CFG->{tuya} || {} }
sub tuya_enabled { my $t = tuya_cfg(); return ($t->{access_id} && $t->{access_secret}) ? 1 : 0 }
sub tuya_base { my $t = tuya_cfg(); return $t->{host} || ('https://' . ($TUYA_HOSTS{ $t->{region} || 'eu' } || $TUYA_HOSTS{eu})); }
# ---- quota of the free IoT Core trial: about 26,000 calls a month, service cut beyond that until the next month.
# Every call is counted and refreshes are spaced out to end the month under 90 % of the quota.
my $TUYA_QUOTA = 26000;
sub tuya_usage {
    my $u = cache_get('tuya_usage') || {};
    my $m = strftime('%Y-%m', localtime);
    return ($u->{month} // '') eq $m ? $u : { month => $m, calls => 0 };
}
sub tuya_count_call {
    open(my $lock, '>', "$CACHE/.tuya_usage.lock") or return;
    flock($lock, LOCK_EX);
    my $u = tuya_usage(); $u->{calls}++; cache_put('tuya_usage', $u);
    close $lock;
}
# seconds per day when we really refresh (not during the screen's night pause)
sub tuya_active_secs {
    my $n = $CFG->{kiosk}{night} || {};
    return 86400 unless $n->{enabled};
    my ($fh, $fm) = ($n->{from} // '23:00') =~ /^(\d{1,2}):(\d{2})$/ or return 86400;
    my ($th, $tm) = ($n->{to}   // '07:00') =~ /^(\d{1,2}):(\d{2})$/ or return 86400;
    my $off = (($th * 60 + $tm) - ($fh * 60 + $fm)) % 1440;
    return (1440 - $off) * 60 || 86400;
}
# minimum interval to stay within the month's remaining budget (40 calls a day kept for commands and tokens)
sub tuya_budget_poll {
    my $u = tuya_usage();
    my @lt = localtime; my ($mon, $year) = ($lt[4], $lt[5] + 1900);
    my $days_in_month = (31, ($year % 4 == 0 && ($year % 100 || $year % 400 == 0)) ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31)[$mon];
    my $days_left = $days_in_month - $lt[3] + 1 - ($lt[2] * 60 + $lt[1]) / 1440;
    my $per_day = ($TUYA_QUOTA * 0.9 - $u->{calls}) / ($days_left > 0.3 ? $days_left : 0.3);
    # never more than 1/30 of the quota per day: we do not know whether Tuya resets the counter on the 1st of the month
    # or on the trial's extension date
    my $cap = $TUYA_QUOTA * 0.9 / 30;
    $per_day = ($per_day > $cap ? $cap : $per_day) - 40;
    return 3600 if $per_day < 24;
    my $p = int(tuya_active_secs() / $per_day) + 1;
    return $p < 60 ? 60 : $p > 3600 ? 3600 : $p;
}
# poll = 0: automatic (the fastest the quota allows); otherwise the chosen value, never faster than the budget
sub tuya_poll {
    my $p = tuya_cfg()->{poll} // 0;
    my $b = tuya_budget_poll();
    return $p && $p > $b ? ($p > 3600 ? 3600 : $p + 0) : $b;
}

# Signed request: returns (result, undef) or (undef, error message).
sub tuya_call {
    my ($method, $path, $query, $body, $no_token) = @_;
    my $t = tuya_cfg();
    my $url = $path;
    $url .= '?' . join('&', map { "$_=$query->{$_}" } sort keys %$query) if $query && %$query;
    my $payload = defined $body ? $JSON->encode($body) : '';
    for my $try (1, 2) {
        my $token = '';
        if (!$no_token) { my $err; ($token, $err) = tuya_token(); return (undef, $err) unless $token; }
        my $ts = sprintf('%.0f', time() * 1000);
        my $sign = uc hmac_sha256_hex($t->{access_id} . $token . $ts . join("\n", $method, sha256_hex($payload), '', $url), $t->{access_secret});
        my @h = ("client_id: $t->{access_id}", "sign: $sign", "t: $ts", 'sign_method: HMAC-SHA256');
        push @h, "access_token: $token" if $token ne '';
        push @h, 'Content-Type: application/json' if defined $body;
        tuya_count_call();
        my ($code, $res) = http(url => tuya_base() . $url, method => $method, headers => \@h, timeout => 20,
                                (defined $body ? (body => $payload) : ()));
        my $d = eval { $JSON->decode($res) };
        return (undef, "Tuya unreachable (HTTP $code)") unless ref $d eq 'HASH';
        return ($d->{result} // 1, undef) if $d->{success};
        my $c = $d->{code} // 0;
        # expired or invalid token: ask for a new one and retry once
        if (!$no_token && $try == 1 && $c =~ /^101[012]$/) { unlink "$CACHE/tuya_token.json"; next; }
        my $m = $TUYA_ERR{$c} || (($d->{msg} // '') =~ /quota/i ? "Tuya trial call quota used up this month: back on the 1st of the month"
                                                                  : ($d->{msg} // 'unknown error'));
        logline("tuya $method $path : $c $m");
        return (undef, "$m (code $c)");
    }
    return (undef, 'token refused');
}
sub tuya_token_ok {
    my ($c) = @_;
    return ($c && $c->{access_token} && ($c->{client} // '') eq tuya_cfg()->{access_id}
            && ($c->{host} // '') eq tuya_base() && time() < ($c->{expire_at} || 0) - 120) ? 1 : 0;
}
# Access token (simple mode, grant_type=1), cached until it expires (usually 2 h).
sub tuya_token {
    my $c = cache_get('tuya_token');
    return ($c->{access_token}, undef) if tuya_token_ok($c);
    # server and refresher may ask for one at the same time: only one at a time
    open(my $lock, '>', "$CACHE/.tuya.lock") or return (undef, 'could not take the Tuya lock');
    flock($lock, LOCK_EX);
    $c = cache_get('tuya_token');
    if (tuya_token_ok($c)) { close $lock; return ($c->{access_token}, undef); }
    my ($r, $err) = tuya_call('GET', '/v1.0/token', { grant_type => 1 }, undef, 1);
    if (ref $r eq 'HASH' && $r->{access_token}) {
        cache_put('tuya_token', { access_token => $r->{access_token}, expire_at => int(time()) + ($r->{expire_time} || 3600),
                                  client => tuya_cfg()->{access_id}, host => tuya_base() });
        close $lock;
        return ($r->{access_token}, undef);
    }
    close $lock;
    return (undef, $err || 'Tuya token refused');
}

# Every device of the Smart Life / Tuya Smart account linked to the project, with its state.
sub tuya_fetch_devices {
    my (@all, $last);
    for (1 .. 10) {
        my %q = (size => 50);
        $q{last_row_key} = $last if defined $last;
        my ($r, $err) = tuya_call('GET', '/v1.0/iot-01/associated-users/devices', \%q);
        return (undef, $err) unless ref $r eq 'HASH';
        push @all, @{ $r->{devices} || [] };
        last unless $r->{has_more} && defined $r->{last_row_key} && $r->{last_row_key} ne '';
        $last = $r->{last_row_key};
    }
    # keep only what is useful: the iPad's memory is limited
    return ([ map { my $d = $_;
                    my %st = map { (($_->{code} // '') => $_->{value}) } grep { ref $_ eq 'HASH' } @{ $d->{status} || [] };
                    # sensors (thermometer, hygrometer): the raw readings are kept too, scaled when displayed
                    my %sens = map { ($_ => $st{$_} + 0) } grep { /^(va_temperature|temp_current|va_humidity|humidity_value|battery_percentage|battery_state)$/ && defined $st{$_} && $st{$_} =~ /^-?\d+(\.\d+)?$/ } keys %st;
                    { id => $d->{id}, name => $d->{name} // $d->{id}, category => $d->{category} // '', online => jbool($d->{online}),
                      (%sens ? (sensors => \%sens) : ()),
                      switches => [ map { my $cd = tuya_countdown_code($_, \%st);
                                          { code => $_, value => jbool($st{$_}),
                                            (defined $cd ? (countdown => $cd, left => $st{$cd} + 0) : ()) } }
                                    sort grep { $_ =~ $TUYA_SWITCH && JSON::PP::is_bool($st{$_}) } keys %st ] } }
              grep { ref $_ eq 'HASH' && ($_->{id} // '') =~ /^\w+$/ } @all ], undef);
}
# countdown built into the device: switch_1 -> countdown_1, switch -> countdown (in seconds)
sub tuya_countdown_code {
    my ($code, $st) = @_;
    my @try = $code =~ /_(\d+)$/ ? ("countdown_$1") : $code eq 'switch_led' ? ('countdown') : ('countdown', 'countdown_1');
    for my $c (@try) { return $c if defined $st->{$c} && $st->{$c} =~ /^\d+$/; }
    return undef;
}
# emojis written as \x{...} (the file is not "use utf8") and available in iOS 9
my ($BULB, $PLUG, $BTN, $FAN, $SNOW, $FIRE) = ("\x{1F4A1}", "\x{1F50C}", "\x{1F518}", "\x{1F300}", "\x{2744}\x{FE0F}", "\x{1F525}");
my %TUYA_ICONS = (dj => $BULB, dd => $BULB, xdd => $BULB, fwd => $BULB, dc => $BULB, tgq => $BULB, cz => $PLUG, pc => $PLUG,
                  kg => $BTN, tdq => $BTN, fs => $FAN, kt => $SNOW, qn => $FIRE, rs => $FIRE);
# One tile per switch: a 3-socket power strip gives 3 tiles.
sub tuya_tiles {
    my ($devs) = @_;
    my @tiles;
    for my $d (@{ $devs || [] }) {
        my @sw = @{ $d->{switches} || [] };
        for my $s (@sw) {
            my $suffix = @sw < 2 ? '' : $s->{code} =~ /usb/ ? ' USB' : $s->{code} =~ /_(\d+)$/ ? " $1" : '';
            push @tiles, { id => "$d->{id}:$s->{code}", name => $d->{name} . $suffix, on => jbool($s->{value}),
                           online => jbool($d->{online}), icon => $TUYA_ICONS{ $d->{category} } || "\x{26A1}",
                           _base => $d->{name}, _left => $s->{left} };
        }
    }
    return \@tiles;
}
# Timer (On/Off, 15, 30, 60 min): set per tile, on by default for a water heater (Doud)
my $TUYA_TIMER_NAMES = qr/doud|dud\b|boiler|heater|chauffe|dood/i;
sub tuya_has_timer { my ($t, $o) = @_; return defined $o->{timer} ? ($o->{timer} ? 1 : 0) : ($t->{_base} =~ $TUYA_TIMER_NAMES ? 1 : 0); }
sub tuya_timers { return cache_get('tuya_timers') || {} }
# remaining seconds: end time remembered by the iPad, otherwise the countdown read from the device
sub tuya_left {
    my ($t, $at) = @_;
    return 0 unless $t->{on};
    my $end = tuya_timers()->{ $t->{id} };
    return int($end - time()) if $end && $end > time();
    my $l = ($t->{_left} || 0) - (time() - ($at || time()));
    return $l > 0 ? int($l) : 0;
}
sub tuya_view {
    return { configured => JSON::PP::false, devices => [] } unless tuya_enabled();
    my $c = cache_get('tuya') or return { configured => JSON::PP::true, devices => [], error => 'first device read in progress' };
    my $opt = tuya_cfg()->{tiles} || {};
    my @out;
    for my $t (@{ tuya_tiles($c->{devices}) }) {
        my $o = $opt->{ $t->{id} } || {};
        next if $o->{hide};
        $t->{name} = $o->{name} if defined $o->{name} && $o->{name} ne '';
        if (tuya_has_timer($t, $o)) { $t->{timer} = JSON::PP::true; $t->{left} = tuya_left($t, $c->{at}); }
        delete @$t{qw(_base _left)};
        push @out, $t;
    }
    my $v = { configured => JSON::PP::true, devices => \@out, groups => tuya_groups_view($c), indoor => tuya_indoor($c) };
    $v->{error} = $c->{error} if $c->{error};
    return $v;
}
# Indoor temperature (and humidity) from a Tuya thermometer: tuya.indoor = sensor id ('none' = nothing; missing = the first one found)
sub tuya_sensors { my ($c) = @_; return grep { ref $_->{sensors} eq 'HASH' && (defined $_->{sensors}{va_temperature} || defined $_->{sensors}{temp_current}) } @{ $c->{devices} || [] }; }
sub tuya_indoor {
    my ($c) = @_;
    my $want = tuya_cfg()->{indoor} // '';
    return undef if $want eq 'none';
    my @s = tuya_sensors($c);
    my ($d) = $want ne '' ? grep { $_->{id} eq $want } @s : @s;
    return undef unless $d;
    my $x = $d->{sensors};
    my $t = $x->{va_temperature} // $x->{temp_current};
    $t /= 10 if defined $x->{va_temperature} || abs($t) >= 60;          # tenths of a degree (227 = 22.7 °C)
    my $h = $x->{va_humidity} // $x->{humidity_value};
    $h /= 10 if defined $h && $h > 100;
    return { name => $d->{name}, temp => sprintf('%.1f', $t) + 0, hum => defined $h ? int($h + 0.5) : undef,
             show_hum => jbool(tuya_cfg()->{indoor_hum} // 1), online => jbool($d->{online}) };
}

# Group buttons: "Bedrooms + bathroom off", "Living room on"... (settings: tuya.groups)
sub tuya_groups { my $g = tuya_cfg()->{groups}; return ref $g eq 'ARRAY' ? $g : []; }
sub tuya_groups_view {
    my ($c) = @_;
    my $opt = tuya_cfg()->{tiles} || {};
    my %tile = map { ($_->{id} => $_) } @{ tuya_tiles($c->{devices}) };
    my @out;
    my $i = 0;
    for my $g (@{ tuya_groups() }) {
        my @m = grep { defined } map { $tile{$_} } @{ $g->{ids} || [] };
        my $on = $g->{action} eq 'on';
        # how many devices are not yet in the wanted state (a hint: the state may be 2 min old)
        my $todo = grep { $_->{online} && ($on ? !$_->{on} : $_->{on}) } @m;     # offline devices do not count
        push @out, { index => $i, name => $g->{name}, action => $g->{action}, count => scalar(@m), todo => $todo + 0,
                     members => join(', ', map { my $o = $opt->{ $_->{id} } || {}; ($o->{name} // '') ne '' ? $o->{name} : $_->{name} } @m) };
        $i++;
    }
    return \@out;
}
sub tuya_group {
    my ($idx) = @_;
    my $g = tuya_groups()->[ $idx // -1 ] or return { error => 'unknown group' };
    my $on = $g->{action} eq 'on' ? 1 : 0;
    my ($ok, @fail) = (0);
    my $c = cache_get('tuya') || {};
    my %name = map { ($_->{id} => $_->{name}) } @{ tuya_tiles($c->{devices}) };
    for my $id (@{ $g->{ids} || [] }) {
        next unless $name{$id};
        my $r = tuya_set($id, $on, 0);
        if ($r->{error}) { push @fail, $name{$id}; } else { $ok++; }
    }
    logline("group $g->{name}: $ok ok" . (@fail ? ", failed: " . join(', ', @fail) : ''));
    my $v = tuya_view();
    $v->{error} = (@fail == 1 ? "$fail[0] did not respond" : scalar(@fail) . " devices did not respond (" . join(', ', @fail) . ")") if @fail;
    return $v;
}
sub refresh_tuya {
    return unless tuya_enabled();
    my ($devs, $err) = tuya_fetch_devices();
    if (!$devs) {
        # keep the last known devices, with the error message
        my $old = cache_get('tuya') || {};
        cache_put('tuya', { devices => $old->{devices} || [], at => $old->{at}, error => $err });
        logline("tuya failed: $err");
        return $err;
    }
    cache_put('tuya', { devices => $devs, at => int(time()) });
    logline("tuya ok (" . scalar(@$devs) . " devices)");
    return undef;
}
# Turns on or off; $secs > 0: scheduled switch-off (on the device if it can do it, otherwise by the iPad)
sub tuya_set {
    my ($tid, $on, $secs) = @_;
    my ($dev, $code) = $tid =~ /^(\w+):(\w+)$/ or return { error => 'unknown device' };
    my $c = cache_get('tuya') or return { error => 'devices not loaded yet' };
    my ($d) = grep { $_->{id} eq $dev } @{ $c->{devices} || [] } or return { error => 'unknown device' };
    my ($s) = grep { $_->{code} eq $code } @{ $d->{switches} || [] } or return { error => 'unknown switch' };
    $on = $s->{value} ? 0 : 1 unless defined $on;
    $secs = $on ? ($secs || 0) : 0;
    my @cmd = ({ code => $code, value => jbool($on) });
    # set the device's countdown to the wanted value (0 = no scheduled switch-off)
    push @cmd, { code => $s->{countdown}, value => $secs + 0 } if $s->{countdown} && ($secs || ($s->{left} || 0) > 0);
    my ($r, $err) = tuya_call('POST', "/v1.0/devices/$dev/commands", undef, { commands => \@cmd });
    return { error => $err } unless defined $r;
    $s->{value} = jbool($on);
    $s->{left} = $secs if $s->{countdown};
    delete $c->{error};
    cache_put('tuya', $c);
    my $tm = tuya_timers();
    if ($secs) { $tm->{$tid} = int(time()) + $secs; } else { delete $tm->{$tid}; }
    cache_put('tuya_timers', $tm);
    logline("tuya $d->{name} -> " . ($on ? 'on' : 'off') . ($secs ? " for " . int($secs / 60) . " min" : ''));
    # read the real state again a few seconds later (the device may refuse or be offline)
    my $t = time() - tuya_poll() + 6; utime $t, $t, "$CACHE/tuya.json";
    return tuya_view();
}
sub tuya_toggle { my ($tid) = @_; return tuya_set($tid, undef, 0); }
# End of a timer: if the device has no countdown, the iPad turns it off.
sub tuya_check_timers {
    my $tm = tuya_timers();
    return unless %$tm;
    my $c = cache_get('tuya') || {};
    for my $tid (grep { $tm->{$_} <= time() } keys %$tm) {
        my ($dev, $code) = split /:/, $tid, 2;
        my ($d) = grep { $_->{id} eq $dev } @{ $c->{devices} || [] };
        my ($s) = $d ? grep { $_->{code} eq $code } @{ $d->{switches} || [] } : ();
        if ($s && !$s->{countdown}) { my $r = tuya_set($tid, 0, 0); logline("timer $tid: " . ($r->{error} || 'off')); }
        else { my $t2 = tuya_timers(); delete $t2->{$tid}; cache_put('tuya_timers', $t2); utime 0, 0, "$CACHE/tuya.json"; }
    }
}
sub tuya_settings {
    my $t = tuya_cfg();
    my $c = tuya_enabled() ? cache_get('tuya') || {} : {};
    my $opt = $t->{tiles} || {};
    return { configured => jbool(tuya_enabled()), access_id => $t->{access_id} // '', has_secret => jbool($t->{access_secret}),
             region => $t->{region} || 'eu', poll => ($t->{poll} // 0) + 0, poll_now => tuya_poll(), calls => tuya_usage()->{calls}, quota => $TUYA_QUOTA, error => $c->{error}, at => $c->{at},
             tiles => [ map { my $o = $opt->{ $_->{id} } || {};
                              { id => $_->{id}, name => $_->{name}, icon => $_->{icon}, online => $_->{online},
                                label => $o->{name} // '', hidden => jbool($o->{hide}), timer => jbool(tuya_has_timer($_, $o)) } }
                        @{ tuya_tiles($c->{devices}) } ],
             groups => [ map { { name => $_->{name}, action => $_->{action}, ids => $_->{ids} } } @{ tuya_groups() } ],
             sensors => [ map { { id => $_->{id}, name => $_->{name} } } tuya_sensors($c) ], indoor => $t->{indoor} // '',
             indoor_hum => jbool($t->{indoor_hum} // 1) };
}

# ---------------------------------------------------------------- Pikud HaOref alerts (Israel's Home Front Command)
# A separate process polls the official feed every 2 s (only reachable from Israeli connections).
# Settings: alert = { enabled, sound, zones => ["\x{5d9}\x{5e8}\x{5d5}\x{5e9}\x{5dc}\x{5d9}\x{5dd}"], shelter => 90 }.
# State written to cache/alert.json, read by the page every 2 s: level = none | early | alarm | end.
# A COMPLEMENT only: it replaces neither the phone nor the sirens.
my $OREF_URL = 'https://www.oref.org.il/warningMessages/alert/Alerts.json';
sub alert_cfg {
    my $a = ref $CFG->{alert} eq 'HASH' ? $CFG->{alert} : {};
    return { enabled => defined $a->{enabled} ? ($a->{enabled} ? 1 : 0) : 1, sound => defined $a->{sound} ? ($a->{sound} ? 1 : 0) : 1,
             zones => (ref $a->{zones} eq 'ARRAY' && @{ $a->{zones} } ? $a->{zones} : [$JERUSALEM]),
             shelter => ($a->{shelter} // '') =~ /^\d+$/ ? $a->{shelter} + 0 : 90 };
}
# level from the alert's title (in Hebrew)
sub alert_level {
    my ($t) = @_;
    return 'end'   if $t =~ /\x{5d4}\x{5e1}\x{5ea}\x{5d9}\x{5d9}\x{5dd}/;                         # "hestayem": the event is over
    return 'early' if $t =~ /\x{5d1}\x{5d3}\x{5e7}\x{5d5}\x{5ea} \x{5d4}\x{5e7}\x{5e8}\x{5d5}\x{5d1}\x{5d5}\x{5ea}|\x{5de}\x{5e7}\x{5d3}\x{5d9}\x{5de}\x{5d4}/;   # "in the next few minutes", "early warning"
    return 'alarm';
}
my %ALERT_TEXT = (end => 'The event is over: you can leave the shelter',
                early => 'Early warning: alerts are expected in the next few minutes',
                alarm => 'Alert: enter the protected space');
sub alert_write { my ($st) = @_; cache_put('alert', $st); }
# wakes the screen and brings the app back to the front (even during Shabbat: safety comes first)
sub alert_wake {
    system(q{(cd /tmp; m=$(su mobile -c "activator current-mode" 2>/dev/null | tail -1); if [ "$m" = lockscreen ]; then su mobile -c "activator send libactivator.system.sleepbutton"; sleep 1; su mobile -c "activator send libactivator.lockscreen.dismiss"; sleep 1; fi; open net.dashboard.kiosk) >/dev/null 2>&1 &});
}
sub alert_loop {
    $0 = 'dashboard-alerts';
    $SIG{$_} = 'DEFAULT' for qw(TERM INT HUP);
    my $parent = getppid();
    my $st = cache_get('alert') || { level => 'none' };
    my ($fails, $last_ok, $last_beat) = (0, 0, 0);
    while (1) {
        if (getppid() != $parent || !kill(0, $parent)) { exit 0; }
        load_config();
        my $cfg = alert_cfg();
        my $now = time();
        # test started from the settings: written directly to cache/alert.json with "test"
        my $cur = cache_get('alert') || {};
        if ($cur->{test}) { $st = $cur; }
        if (!$cfg->{enabled}) {
            alert_write({ level => 'none', disabled => JSON::PP::true }) if ($st->{level} // '') ne 'none' || !$st->{disabled};
            $st = { level => 'none', disabled => 1 };
            sleep 5; next;
        }
        my ($code, $body) = http(url => $OREF_URL, timeout => 6,
                                 headers => ['Referer: https://www.oref.org.il/', 'X-Requested-With: XMLHttpRequest']);
        my $changed = 0;
        if ($code == 200) {
            $fails = 0; $last_ok = $now;
            $body = decode('UTF-8', $body); $body =~ s/^\x{feff}//; $body =~ s/^\s+|\s+$//g;
            my $d = $body ne '' ? eval { JSON::PP->new->decode($body) } : undef;
            if (ref $d eq 'HASH' && ref $d->{data} eq 'ARRAY') {
                my @mine = grep { my $area = $_; grep { index($area, $_) >= 0 } @{ $cfg->{zones} } } @{ $d->{data} };
                if (@mine) {
                    my $lvl = alert_level($d->{title} // '');
                    my $key = ($d->{id} // '') . "|$lvl";
                    if (($st->{key} // '') ne $key) {
                        $st = { level => $lvl, key => $key, title => $d->{title} // '', text => $ALERT_TEXT{$lvl}, areas => \@mine,
                                desc => $d->{desc} // '', start => $now, shelter => $cfg->{shelter}, sound => jbool($cfg->{sound}) };
                        logline("ALERT $lvl: " . join(', ', @mine));
                        alert_wake() if $lvl ne 'end';
                        $changed = 1;
                    }
                    $st->{seen} = $now;
                }
            }
        } else { $fails++; }
        # end of display: alert or early warning 10 min after it was last seen, end of the event after 3 min
        my $lvl = $st->{level} // 'none';
        my $ttl = $st->{test} ? 25 : $lvl eq 'end' ? 180 : 600;
        if ($lvl ne 'none' && $now - ($st->{test} ? $st->{start} : ($st->{seen} // $st->{start} // 0)) > $ttl) {
            $st = { level => 'none' }; $changed = 1;
        }
        # feed status (for the settings), updated at most every 60 s so as not to wear out the flash memory
        if ($changed || $now - $last_beat >= 60 || ($fails == 3)) {
            $st->{feed_ok} = jbool($fails < 3); $st->{last_ok} = $last_ok;
            alert_write($st); $last_beat = $now;
        }
        sleep 2;
    }
}
# test from the settings: shows the alert screen for 25 s, without asking Pikud HaOref anything
sub alert_test {
    my ($lvl) = @_;
    $lvl = 'alarm' unless ($lvl // '') =~ /^(early|alarm|end)$/;
    my $cfg = alert_cfg();
    alert_write({ level => $lvl, test => JSON::PP::true, key => "test|$lvl", title => 'TEST', text => "TEST \x{2014} $ALERT_TEXT{$lvl}",
                  areas => [ $cfg->{zones}[0] ], start => time(), shelter => $cfg->{shelter}, sound => jbool($cfg->{sound}), feed_ok => JSON::PP::true, last_ok => time() });
    alert_wake() if $lvl ne 'end';
    return { ok => JSON::PP::true, message => "Test started for 25 seconds." };
}

# ---------------------------------------------------------------- network name (Bonjour / mDNS)
# iOS 9 does not announce the iPad's name by itself: this small responder answers "dashboard.local" -> the iPad's address,
# so the settings open from a phone at http://dashboard.local/settings (iPhone, Mac; Android depending on the model).
# turn the screen on only when someone is in front of it (iPad camera): presence = { enabled, minutes }
# automatic brightness following the sun: bright = { enabled, day, night } (percentages)
sub bright_cfg {
    my $b = ref $CFG->{bright} eq 'HASH' ? $CFG->{bright} : {};
    my $v = sub { my ($x, $def) = @_; return ($x // '') =~ /^\d+$/ && $x >= 5 && $x <= 100 ? $x + 0 : $def; };
    return { enabled => jbool(exists $b->{enabled} ? $b->{enabled} : 1), day => $v->($b->{day}, 80), night => $v->($b->{night}, 30) };
}
sub presence_cfg { my $p = ref $CFG->{presence} eq 'HASH' ? $CFG->{presence} : {}; return { enabled => jbool($p->{enabled}), minutes => ($p->{minutes} // '') =~ /^\d+(\.5)?$/ ? $p->{minutes} + 0 : 5 }; }
sub net_name { my $n = lc($CFG->{net_name} // 'dashboard'); $n =~ s/[^a-z0-9-]//g; return $n ne '' ? $n : 'dashboard'; }
sub dns_name { my ($n) = @_; return join('', map { chr(length $_) . $_ } split /\./, $n) . "\0"; }
# reads a name in a DNS packet (with compression); returns (name, position after the name)
sub dns_read_name {
    my ($buf, $pos) = @_;
    my (@l, $end, $jumps);
    while ($pos < length $buf) {
        my $len = ord substr($buf, $pos, 1);
        if ($len == 0) { $pos++; last; }
        if (($len & 0xC0) == 0xC0) {
            $end //= $pos + 2;
            $pos = (($len & 0x3F) << 8) | ord substr($buf, $pos + 1, 1);
            return (undef, undef) if ++$jumps > 10;
            next;
        }
        push @l, substr($buf, $pos + 1, $len);
        $pos += 1 + $len;
    }
    return (lc join('.', @l), $end // $pos);
}
sub mdns_answer {
    my ($name, $ip, $flush) = @_;
    return dns_name($name) . pack('nnNn', 1, $flush ? 0x8001 : 1, 120, 4) . inet_aton($ip);
}
sub mdns_loop {
    $0 = 'dashboard-mdns';
    $SIG{$_} = 'DEFAULT' for qw(TERM INT HUP);
    my $parent = getppid();
    my $s;
    socket($s, PF_INET, SOCK_DGRAM, 17) or exit 0;                      # 17 = UDP
    setsockopt($s, SOL_SOCKET, SO_REUSEADDR, 1);
    my $reuseport = eval { Socket::SO_REUSEPORT() } || 0x0200;           # iOS's own responder shares this port too
    setsockopt($s, SOL_SOCKET, $reuseport, 1);
    bind($s, sockaddr_in(5353, INADDR_ANY)) or do { logline("mdns : port 5353 indisponible ($!)"); exit 0; };
    setsockopt($s, IPPROTO_IP, IP_ADD_MEMBERSHIP, pack_ip_mreq(inet_aton('224.0.0.251'), INADDR_ANY))
        or logline("mdns: could not join the multicast group ($!)");
    my $mcast = sockaddr_in(5353, inet_aton('224.0.0.251'));
    my $sel = IO::Select->new($s);
    my ($last_announce, $announced_ip) = (0, '');
    logline("mdns : " . net_name() . ".local");
    while (1) {
        if (getppid() != $parent || !kill(0, $parent)) { exit 0; }
        load_config();
        my $fqdn = net_name() . '.local';
        my $ip = lan_ip();
        # unsolicited announcement at startup, when the address changes, then every 10 min
        if ($ip && ($ip ne $announced_ip || time() - $last_announce > 600)) {
            send($s, pack('nnnnnn', 0, 0x8400, 0, 1, 0, 0) . mdns_answer($fqdn, $ip, 1), 0, $mcast);
            ($last_announce, $announced_ip) = (time(), $ip);
        }
        next unless $sel->can_read(30);
        my $from = recv($s, my $buf, 1500, 0) or next;
        next if length $buf < 12;
        my ($id, $flags, $qd) = unpack('nnn', $buf);
        next if $flags & 0x8000 || !$ip;                                 # only questions are read
        my $pos = 12;
        for (1 .. $qd) {
            my ($qname, $p) = dns_read_name($buf, $pos);
            last unless defined $qname && $p + 4 <= length $buf;
            my ($qtype, $qclass) = unpack('nn', substr($buf, $p, 4));
            $pos = $p + 4;
            next unless $qname eq $fqdn && ($qtype == 1 || $qtype == 255);
            my ($port) = sockaddr_in($from);
            if ($port != 5353) {
                # "classic" question (any port): direct answer, with the question and the same ID
                send($s, pack('nnnnnn', $id, 0x8400, 1, 1, 0, 0) . dns_name($fqdn) . pack('nn', 1, 1) . mdns_answer($fqdn, $ip, 0), 0, $from);
            } elsif ($qclass & 0x8000) {
                send($s, pack('nnnnnn', 0, 0x8400, 0, 1, 0, 0) . mdns_answer($fqdn, $ip, 1), 0, $from);   # direct answer requested
            } else {
                send($s, pack('nnnnnn', 0, 0x8400, 0, 1, 0, 0) . mdns_answer($fqdn, $ip, 1), 0, $mcast);
            }
        }
    }
}

# ---------------------------------------------------------------- refresh process
sub updater_loop {
    $0 = 'dashboard-updater';
    $SIG{$_} = 'DEFAULT' for qw(TERM INT HUP);
    my $parent = getppid();
    while (1) {
        # if the main server is gone, stop too (no orphan)
        if (getppid() != $parent || !kill(0, $parent)) { logline("refresher $$: server gone, stopping"); exit 0; }
        load_config();
        write_screen_state();
        eval { refresh_weather() if cache_age('weather') > 15 * 60; 1 } or logline("weather: $@");
        eval { refresh_news()    if ($CFG->{band} || 'auto') eq 'news' && cache_age('news') > 10 * 60; 1 } or logline("news: $@");
        eval { refresh_shabbat() if cache_age('shabbat') > 6 * 3600; 1 } or logline("shabbat: $@");
        eval { refresh_hdate(); 1 } or logline("date hebraique: $@");
        eval { refresh_keep()    if cache_age('keep')    > 60;      1 } or logline("keep: $@");
        # Tuya: limited call quota on the free project, so no reading at night or when the panel is hidden
        eval { refresh_tuya()    if tuya_enabled() && $CFG->{display}{tuya} && screen_state() ne 'night'
                                    && cache_age('tuya') > tuya_poll(); 1 } or logline("tuya: $@");
        eval { tuya_check_timers() if tuya_enabled(); 1 } or logline("timer: $@");
        eval { net_check(); 1 } or logline("network: $@");
        eval { refresh_cityname() if ($CFG->{city_lang} // 'local') eq 'local'; 1 } or logline("place name: $@");
        sleep 5;
    }
}

# ---------------------------------------------------------------- HTTP
my %MIME = (html => 'text/html; charset=utf-8', css => 'text/css; charset=utf-8', js => 'application/javascript; charset=utf-8',
            png => 'image/png', ico => 'image/x-icon', wav => 'audio/wav', json => 'application/json; charset=utf-8', ttf => 'font/ttf', txt => 'text/plain; charset=utf-8');
sub respond {
    my ($c, $code, $type, $body, $cache) = @_;
    my $txt = $code == 200 ? 'OK' : $code == 404 ? 'Not Found' : $code == 502 ? 'Bad Gateway' : 'Error';
    print $c "HTTP/1.0 $code $txt\r\nContent-Type: $type\r\nContent-Length: " . length($body) . "\r\nCache-Control: " . ($cache || 'no-store') . "\r\nConnection: close\r\n\r\n$body";
}
sub send_json { my ($c, $d, $code) = @_; respond($c, $code || 200, $MIME{json}, $JSON->encode($d)); }
# Responses requested very often by every open screen: the already computed JSON is kept as long as the files
# it depends on have not changed (and at most $ttl seconds). Otherwise the iPad's old CPU saturates
# (JSON::PP is slow) and the server takes several seconds to answer.
my %MEMO;
sub memo_json {
    my ($key, $ttl, $deps, $fn) = @_;
    my $sig = join '|', $CFG_MTIME // '', map { my @s = stat("$CACHE/$_"); @s ? "$s[1]-$s[9]-$s[7]" : '-' } @$deps;
    my $m = $MEMO{$key};
    return $m->{body} if $m && $m->{sig} eq $sig && time() - $m->{at} < $ttl;
    my $body = $JSON->encode($fn->());
    $MEMO{$key} = { sig => $sig, body => $body, at => time() };
    return $body;
}
# cache file already in JSON: sent as is, without decoding or re-encoding it
sub send_file_json {
    my ($c, $name, $fallback) = @_;
    if (open(my $fh, '<', "$CACHE/$name.json")) { binmode $fh; local $/; my $b = <$fh>; close $fh; return respond($c, 200, $MIME{json}, $b); }
    return send_json($c, $fallback, $fallback->{error} ? 502 : 200);
}

sub handle {
    my ($c) = @_;
    local $/ = "\r\n";
    my $line = <$c> // return; $line =~ s/\r?\n$//;
    my ($method, $path) = split / /, $line;
    return unless $method && $path;
    my %h; while (defined(my $l = <$c>)) { $l =~ s/\r?\n$//; last if $l eq ''; $h{lc $1} = $2 if $l =~ /^([^:]+):\s*(.*)$/; }
    my $body = '';
    if ($h{'content-length'}) { read($c, $body, $h{'content-length'}); }
    my %q;
    if ($path =~ s/\?(.*)//) { for (split /&/, $1) { my ($k, $v) = split /=/, $_, 2; $v //= ''; $v =~ s/\+/ /g; $v =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge; $q{$k} = decode("UTF-8", $v); } }
    my $data = $body ne "" ? (eval { $JSON->decode($body) } || {}) : {};
    logline("$method $path") if $path !~ m{\.(css|js|png|ico)$};
    load_config();

    if ($method eq 'GET') {
        if ($path eq '/api/config')  {
            my $rl = cache_get('reload') || {};
            return send_json($c, { city => city_display(), keep => jbool(keep_enabled()), tuya => jbool(tuya_enabled()),
                                   news => { enabled => jbool($CFG->{news}{enabled}), speed => $CFG->{news}{speed} },
                                   display => { map { $_ => jbool($CFG->{display}{$_}) } qw(clock weather keep tuya gear battery wifi fx) },
                                   weather_days => $CFG->{weather}{days} + 0, clock_font => $CFG->{clock_font} || 'avenir', clock_format => ($CFG->{clock_format} // '24') . '', shabbat => shabbat_state(),
                                   presence => presence_cfg(), bright => bright_cfg(), hdate => do { my $h = cache_get('hdate'); $h ? { fr => $h->{fr}, he => $h->{he} } : undef },
                                   keep_opts => { show_checked => jbool($CFG->{keep}{show_checked}), allow_add => jbool($CFG->{keep}{allow_add}) },
                                   screen => screen_state(),
                                   page => ((cache_get('screen_page') || {})->{page} // 'home'),
                                   rev => "$CFG_MTIME-" . ($rl->{at} // 0), now => int(time() * 1000) }); }
        if ($path eq '/api/settings') { return send_json($c, public_config()); }
        if ($path eq '/api/geocode')  { return send_json($c, geocode($q{q} // '')); }
        if ($path eq '/api/locate')   { my $r = locate($q{lat}, $q{lon}); return send_json($c, $r, $r->{error} ? 502 : 200); }
        if ($path eq '/api/testfeed') { my ($src, $t) = fetch_feed($q{url} // '', 3); return send_json($c, defined $src ? { source => $src, titles => $t } : { error => $t }); }
        if ($path eq '/settings')     { $path = '/settings.html'; }
        if ($path eq '/board')        { $path = '/board.html'; }
        if ($path eq '/api/weather') { return send_file_json($c, 'weather', { error => 'no weather yet' }); }
        if ($path eq '/api/alert')   { return send_file_json($c, 'alert', { level => 'none' }); }
        if ($path eq '/api/net')     { return respond($c, 200, $MIME{json}, $JSON->encode(net_status())); }
        if ($path eq '/api/board')   { return send_json($c, board_view()); }
        if ($path eq '/api/board/autos') { return send_json($c, board_autos(($q{refresh} // '') eq '1')); }
        if ($path eq '/api/events')  { return respond($c, 200, $MIME{json}, memo_json('events', 600, [qw(shabbat.json)], \&events_view)); }
        if ($path eq '/api/band')    { return respond($c, 200, $MIME{json}, memo_json('band', 60, [qw(weather.json shabbat.json)], \&band_view)); }
        if ($path eq '/api/news')    { return send_file_json($c, 'news', { items => [] }); }
        if ($path eq '/api/keep')    {
            return respond($c, 200, $MIME{json}, memo_json('keep', 60, [qw(keep_nodes.json keep.json)], sub {
                my $cached = cache_get('keep');
                my $d = -e "$CACHE/keep_nodes.json" ? keep_view(keep_state()) : ($cached || keep_view(undef));
                $d->{offline} = JSON::PP::true if $cached && $cached->{offline};
                return $d;
            }));
        }
        if ($path eq '/api/tuya')    { return respond($c, 200, $MIME{json}, memo_json('tuya', 15, [qw(tuya.json tuya_timers.json)], \&tuya_view)); }
        $path = '/index.html' if $path eq '/';
        return respond($c, 404, 'text/plain', 'not found') if $path =~ /\.\./ || !-f "$WWW$path";
        my ($ext) = $path =~ /\.(\w+)$/;
        open(my $fh, '<', "$WWW$path") or return respond($c, 404, 'text/plain', 'not found');
        binmode $fh; local $/; my $content = <$fh>; close $fh;
        # Safari and iOS 9's web view keep style.css and app.js in memory despite "no-cache":
        # the page requests them with a version number (file date), so every update is loaded.
        if (($ext // '') eq 'html') {
            $content =~ s{(href|src)="(style\.css|app\.js)"}{ my @st = stat("$WWW/$2"); qq($1="$2?v=) . ($st[9] || 0) . '"' }ge;
        }
        return respond($c, 200, $MIME{ lc($ext || 'html') } || 'application/octet-stream', $content,
                       ($ext // '') =~ /^(html|js|css)$/ ? 'no-store, no-cache, must-revalidate'
                       : ($ext // '') =~ /^(png|jpg|svg|wav|ttf)$/i ? 'max-age=86400' : 'no-cache');   # images and sounds: cached for a day (otherwise the list flickers)
    }
    if ($method eq 'POST') {
        my $res;
        if    ($path eq '/api/keep/toggle') { $res = keep_toggle($data->{id} // ''); }
        elsif ($path eq '/api/kiosklog')    { my $m = ($data->{msg} // '') =~ s/[^\w :.,'-]//gr; logline('screen: ' . substr($m, 0, 120)); $res = { ok => JSON::PP::true }; }
        elsif ($path eq '/api/keep/chip')   { $res = keep_enabled() ? keep_chip(name => $data->{name}, id => $data->{id}, delta => $data->{delta}) : { error => 'Keep not connected' }; }
        elsif ($path eq '/api/keep/add')    { my $t = $data->{text} // ''; $t =~ s/^\s+|\s+$//g; $res = $t ne '' ? keep_add($t) : { error => 'empty text' }; }
        elsif ($path eq '/api/tuya/group') { $res = tuya_enabled() ? tuya_group($data->{index}) : { error => 'Tuya not configured yet' }; }
        elsif ($path eq '/api/tuya/timer') {
            # minutes: 0 = turn off, -1 = turn on with no limit, 15/30/60 = turn on for that long
            my $m = $data->{minutes} // ''; $m = '' unless $m =~ /^-?\d+$/ && $m >= -1 && $m <= 240;
            $res = !tuya_enabled() ? { error => 'Tuya not configured yet' } : $m eq '' ? { error => 'invalid duration' }
                 : tuya_set($data->{id} // '', $m != 0 ? 1 : 0, $m > 0 ? $m * 60 : 0);
        }
        elsif ($path eq '/api/tuya/toggle') { $res = tuya_enabled() ? tuya_toggle($data->{id} // '') : { error => 'Tuya not configured yet' }; }
        elsif ($path eq '/api/tuya/refresh') {
            # settings button: immediate read of the devices to check the credentials
            my $err = tuya_enabled() ? refresh_tuya() : 'enter the Access ID and the Access Secret first';
            $res = $err ? { error => $err } : { ok => JSON::PP::true, config => public_config() };
        }
        elsif ($path eq '/api/settings')    { $res = save_settings($data); }
        elsif ($path eq '/api/action')      { $res = do_action($data->{action} // ''); }
        elsif ($path eq '/api/board')       { $res = board_save($data); }
        else { return send_json($c, { error => 'not found' }, 404); }
        return send_json($c, $res, $res->{error} ? 502 : 200);
    }
    respond($c, 404, 'text/plain', 'not found');
}

# ---------------------------------------------------------------- memory (jetsam)
# iOS 9 limits unknown services to 5 MB and kills them without warning beyond that ("jetsam").
# memorystatus_control (syscall 440) lets a root process raise its own limit.
sub raise_memory_limit {
    my $pid = $$ + 0;
    my $r = eval { syscall(440, 6, $pid, 64, 0, 0) };          # SET_JETSAM_TASK_LIMIT: 64 MB
    my $prio = pack("l x4 V V", 14, 0, 0);                       # SET_PRIORITY_PROPERTIES: priority 14
    my $p = eval { syscall(440, 2, $pid, 0, $prio, length $prio) };
    logline("memory limit pid $pid: " . ((defined $r && $r == 0) ? "64 MB" : "failed ($!)")
            . ", priorite : " . ((defined $p && $p == 0) ? "14" : "inchangee"));
}


# ---------------------------------------------------------------- Tuya settings board (Shabbat, holidays, week)
# /board page. The plan is in board.json (next to config.json, so as not to reload the wall screen).
# The times (start = sunset - 36 min, end = sunset + 35 min) are computed by the page.
# Step 2: read-only on the Tuya side (automations read once, kept 10 min). Writing will come in step 3.
sub board_home { my $h = tuya_cfg()->{home_id} // '5366706'; $h =~ s/\D//g; return $h; }
sub board_plan { my $p = read_json("$HERE/board.json"); return ref $p eq 'HASH' ? $p : undef; }
sub board_save {
    my ($d) = @_;
    return { error => 'plan invalide' } unless ref $d->{plan} eq 'HASH';
    my $txt = $JSON->encode($d->{plan});
    return { error => 'plan too large' } if length($txt) > 200_000;
    write_json("$HERE/board.json", $d->{plan}) or return { error => 'could not write the file' };
    logline("board: plan saved");
    return { ok => JSON::PP::true, saved_at => int(time()) };
}
my @BOARD_DAYS = qw(Sun Mon Tue Wed Thu Fri Sat);
sub board_loops { my ($l) = @_; $l //= ''; return 'every day' if $l eq '1111111'; return '' if $l !~ /1/;
                  return join(', ', map { $BOARD_DAYS[$_] } grep { substr($l, $_, 1) eq '1' } 0 .. 6); }
sub board_min { my ($m) = @_; return '' unless $m; return ($m > 0 ? '+' : "\x{2212}") . abs($m) . ' min'; }
# readable summary of a Tuya automation
sub board_summary {
    my ($a, $names, $rules) = @_;
    my @c;
    for my $c (@{ $a->{conditions} || [] }) {
        my $d = $c->{display} || {};
        if (($c->{entity_type} // 0) == 16) {
            for my $e (@{ $d->{expr} || [] }) {
                my $t = ($e->{type} // '') eq 'sunrise' ? 'sunrise' : 'sunset';
                my $off = $e->{$e->{type} // 'sunset'} // 0;
                my $l = board_loops($e->{loops});
                push @c, $t . ($off ? ' ' . board_min($off) : '') . ($l ne '' ? " ($l)" : '');
            }
        } elsif (($c->{entity_type} // 0) == 6) {
            my $l = board_loops($d->{loops});
            push @c, ($d->{time} // '?') . ($l ne '' ? " ($l)" : ' on ' . ($d->{date} // '?'));
        } elsif (($c->{entity_type} // 0) == 1) {
            my $n = $names->{ $c->{entity_id} // '' } // 'device';
            my $v = $d->{value};
            push @c, "$n " . (JSON::PP::is_bool($v) ? ($v ? 'turns on' : 'turns off') : (($d->{code} // '') . ' = ' . ($v // '')));
        } else { push @c, 'condition ' . ($c->{entity_id} // ''); }
    }
    my @a;
    for my $x (@{ $a->{actions} || [] }) {
        my $ex = $x->{action_executor} // '';
        my $p = $x->{executor_property} || {};
        if ($ex eq 'delay') { push @a, 'pause ' . (($p->{minutes} // 0) + 0) . ' min' . (($p->{seconds} // 0) ? ' ' . $p->{seconds} . ' s' : ''); }
        elsif ($ex eq 'dpIssue') {
            my $n = $names->{ $x->{entity_id} // '' } // 'device';
            my @k = keys %$p;
            if (@k == 1 && JSON::PP::is_bool($p->{ $k[0] })) { push @a, "$n : " . ($p->{ $k[0] } ? 'turn on' : 'turn off'); }
            else { push @a, "$n : " . join(', ', map { "$_ = " . (ref $p->{$_} ? $JSON->encode($p->{$_}) : $p->{$_}) } sort @k); }
        }
        elsif ($ex eq 'ruleEnable')  { push @a, 'enable "' . ($rules->{ $x->{entity_id} // '' } // '?') . '"'; }
        elsif ($ex eq 'ruleDisable') { push @a, 'disable "' . ($rules->{ $x->{entity_id} // '' } // '?') . '"'; }
        elsif ($ex eq 'appPushTrigger') { push @a, 'notification'; }
        elsif ($ex eq 'irIssue' || $ex eq 'irIssueVii') { push @a, ($names->{ $x->{entity_id} // '' } // 'infrared') . ': infrared key'; }
        else { push @a, $ex; }
    }
    my $match = ($a->{match_type} // 1) == 2 ? 'AND' : 'OR';
    return { id => $a->{automation_id}, name => $a->{name} // '', enabled => jbool($a->{enabled}),
             when => join(" $match ", @c), actions => \@a, has_pre => jbool(@{ $a->{preconditions} || [] } ? 1 : 0) };
}
sub board_autos {
    my ($force) = @_;
    my $c = cache_get('board_autos');
    return $c if $c && !$force && time() - ($c->{at} // 0) < 600;
    my ($r, $err) = tuya_call('GET', '/v1.0/homes/' . board_home() . '/automations');
    return { %{ $c || {} }, error => $err } unless ref $r eq 'ARRAY';
    my %names = map { (($_->{id} // '') => $_->{name}) } @{ (cache_get('tuya') || {})->{devices} || [] };
    my %rules = map { (($_->{automation_id} // '') => $_->{name}) } @$r;
    my $v = { at => int(time()), autos => [ map { board_summary($_, \%names, \%rules) } @$r ] };
    cache_put('board_autos', $v);
    logline('board : ' . scalar(@$r) . ' automatisations lues');
    return $v;
}
sub board_view {
    my $devs = (cache_get('tuya') || {})->{devices} || [];
    return { plan => board_plan(), lat => $CFG->{lat}, lon => $CFG->{lon}, city => city_display(),
             devices => [ map { { id => $_->{id}, name => $_->{name}, online => $_->{online} } }
                          grep { @{ $_->{switches} || [] } || ($_->{category} // '') =~ /^(infrared|wnykq)/ } @$devs ] };
}

# ---------------------------------------------------------------- startup
raise_memory_limit();
my $srv = IO::Socket::INET->new(LocalAddr => '0.0.0.0', LocalPort => $PORT, Proto => 'tcp', Listen => 16, ReuseAddr => 1)
    or die "port $PORT indisponible : $!\n";
# stop a refresher left over from a previous run
if (open(my $pf, '<', "$CACHE/updater.pid")) { my $old = <$pf>; close $pf; chomp $old if defined $old; kill 'KILL', $old if $old && $old =~ /^\d+$/ && $old != $$; }
my $child = fork();
die "fork: $!" unless defined $child;
if ($child == 0) { close $srv; raise_memory_limit(); updater_loop(); exit 0; }
if (open(my $pf, '>', "$CACHE/updater.pid")) { print $pf $child; close $pf; }
# alerts process, separate so it never waits behind the weather, Keep or Tuya
if (open(my $pf, '<', "$CACHE/alerts.pid")) { my $old = <$pf>; close $pf; chomp $old if defined $old; kill 'KILL', $old if $old && $old =~ /^\d+$/ && $old != $$; }
my $alerts = fork();
die "fork: $!" unless defined $alerts;
if ($alerts == 0) { close $srv; raise_memory_limit(); alert_loop(); exit 0; }
if (open(my $pf, '>', "$CACHE/alerts.pid")) { print $pf $alerts; close $pf; }
# network name (dashboard.local)
if (open(my $pf, '<', "$CACHE/mdns.pid")) { my $old = <$pf>; close $pf; chomp $old if defined $old; kill 'KILL', $old if $old && $old =~ /^\d+$/ && $old != $$; }
my $mdns = fork();
if (defined $mdns && $mdns == 0) { close $srv; mdns_loop(); exit 0; }
if ($mdns && open(my $pf, '>', "$CACHE/mdns.pid")) { print $pf $mdns; close $pf; }
my $stopping = 0;
for my $sig (qw(TERM INT HUP QUIT)) {
    $SIG{$sig} = sub { $stopping = 1; logline("signal $sig received, stopping"); kill 'TERM', grep { $_ } $child, $alerts, $mdns; exit 0 };
}
$SIG{PIPE} = 'IGNORE';
END { if (defined $child && $child > 0 && !$stopping) { kill 'TERM', grep { $_ } $child, $alerts, $mdns; } }
logline("iPad dashboard: http://localhost:$PORT/  (updater pid $child)");
# also on the standard web port (80) when possible: http://dashboard.local/settings, without ":8080"
my $srv80 = $PORT != 80 ? IO::Socket::INET->new(LocalAddr => '0.0.0.0', LocalPort => 80, Proto => 'tcp', Listen => 16, ReuseAddr => 1) : undef;
logline($srv80 ? "also on port 80" : "port 80 unavailable, only $PORT");
my $listen = IO::Select->new(grep { $_ } $srv, $srv80);
while (1) {
    for my $l ($listen->can_read(60)) {
        # accept() may fail now and then (client gone before being served): carry on
        my $c = $l->accept() or next;
        binmode $c;
        eval { handle($c); 1 } or logline("requete: $@");
        close $c;
    }
}
