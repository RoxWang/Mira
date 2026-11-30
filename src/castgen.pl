#!/usr/bin/perl
#
# 生成 Mira 的播放页副本。
#
# 用法： castgen.pl <模板页 view.html> <当前视频路径> <输出文件>
#
# 干四件事：
#   1. 扫当前视频所在文件夹，把同目录所有视频按名字排序 → 播放列表
#   2. 给每个视频找同名字幕（.dual.srt / .zh-Hans.srt / .srt / .en.srt），
#      把内容直接嵌进页面 —— 因为 file:// 页面没有权限去读旁边的文件，
#      只有启动脚本读得到，所以在这里一次读好塞进去
#   3. 把「当前视频 + 列表」写进模板页的 <!--CAST--> 位置，输出副本
#
# 全程只读，不改任何原始文件。
#
# ⚠️ macOS 隐私权限（TCC）：Mira 是个有 bundle id 的 app，系统默认不让它列
#    Downloads / Documents / Desktop 里的东西 —— 实测同一个脚本在 ~/Movies 列得出
#    42 条，在 ~/Downloads 列得 0 条。这是苹果的规矩，不是 bug。
#    列不出来也不报错：退化成「只有这一部」，页面照样能直接播，
#    并且告诉用户去哪里点一下开关（见 Resources/Scripts/main.scpt）。

use strict;
use warnings;
use Digest::MD5 qw(md5_hex);   # 给每部片的重封装产物算一个独立目录名

my ($page, $video, $out) = @ARGV;
die "usage: castgen.pl <page> <video> <out>\n" unless defined $page && defined $video && defined $out;

my $html = '';
if (open(my $fh, '<:raw', $page)) { local $/; $html = <$fh>; close $fh; }
die "cannot read page\n" unless length $html;

my $marker = '<!--CAST-->';
my $pos = index($html, $marker);
die "marker not found\n" if $pos < 0;

# ── 当前视频所在目录 ──
(my $dir = $video) =~ s{/[^/]+$}{};
$dir = '.' unless $dir ne '';

sub jesc {
    my $s = shift;
    return '' unless defined $s;
    $s =~ s/\\/\\\\/g;
    $s =~ s/"/\\"/g;
    $s =~ s/\n/\\n/g;
    $s =~ s/\t/\\t/g;
    $s =~ s/</\\u003c/g;
    $s =~ s/>/\\u003e/g;
    $s =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f]//g;
    return $s;
}

sub uesc {
    my $s = shift;
    $s =~ s/([^A-Za-z0-9_.~\/])/sprintf('%%%02X', ord($1))/ge;
    return $s;
}

sub udec {
    my $s = shift;
    $s =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
    return $s;
}

sub dstr {
    my $s = int(shift);
    return '' if $s <= 0;
    my $h = int($s / 3600);
    my $m = int(($s % 3600) / 60);
    return $h ? sprintf('%d:%02d:%02d', $h, $m, $s % 60)
              : sprintf('%d:%02d', $m, $s % 60);
}

# 体积：小文件别显示成「0 MB」——列表里几十 MB 以下的短剧集很常见
sub szstr {
    my $b = shift;
    return '' unless defined $b && $b > 0;
    return sprintf('%.1f GB', $b / 1073741824) if $b >= 1073741824;
    return sprintf('%.0f MB', $b / 1048576)    if $b >= 1048576;
    return sprintf('%.0f KB', $b / 1024);
}

my $VIDRE = qr/\.(?:mp4|m4v|mov|mkv|webm|avi|ts|m2ts|mts|flv|wmv|asf|mpg|mpeg|mpe|vob|rm|rmvb|3gp|3g2|ogv|ogg|divx|f4v|m4a|mp3|flac|wav|aac|ac3|opus)$/i;

# Chrome（也就是 Mira 底下那层）认的容器。不在名单里的就要重封装。
# 注意：这是**换盒子不是转码**，音画质 100% 不动，一个 47 分钟的片子一两秒就好。
my %OKCT = map { $_ => 1 } qw(mp4 m4v mov mkv webm ogv ogg 3gp 3g2 m4a mp3 flac wav aac opus);

# Chrome 认的视频编码。认不了的话换盒子也没用，那种只能真转码。
my %OKVC = map { lc($_) => 1 } qw(h264 avc avc1 vp8 vp9 av01 av1 hevc hvc1 hev1 mpeg4 mpeg4p2 theora);

# ── 1. 直接读目录：有权限时最快，几十毫秒 ──
# ⚠️ macOS 从 U 盘 / 压缩包 / 网络盘拷进来的文件，旁边会多一个 `._同名` 的
#    AppleDouble 伴生文件，存扩展属性和代码签名（发布包签名也靠它）。它跟原视频
#    同名、同扩展名，只有几百字节，却会被下面的扩展名正则当成视频收进列表 ——
#    播放列表凭空多一倍，点开还报「这个视频打不开」。同理还有 .DS_Store。
#    点开头的隐藏文件在 Finder 里根本看不见，一律不收。
sub listByOpendir {
    my ($d) = @_;
    my @f = ();
    if (opendir(my $dh, $d)) {
        @f = sort grep { /$VIDRE/ && !/^\./ && -f "$d/$_" } readdir($dh);
        closedir($dh);
    }
    return @f;
}

my @files = listByOpendir($dir);
my $blocked = 0;
if (!@files) {
    # 目录列不出来：把这个视频自己放进去，页面起码能直接播，
    # 并打上 blocked 标记 —— 页面据此告诉用户去哪里开权限
    $blocked = 1;
    (my $n = $video) =~ s{.*/}{};
    @files = ($n) if $n =~ /$VIDRE/ && $n !~ /^\./;
}
splice(@files, 400) if @files > 400;      # 文件夹再大也不做无限列表

# ── 每集时长 ──
# 走 Spotlight 的元数据（mdls），一次调用把整个文件夹问完，几十毫秒就回来。
# 拿不到（没索引 / 被隐私权限挡住）就留空，列表里那格不显示，不影响别的。
my @dur = ('') x scalar(@files);
if (!$blocked) {
    my @paths = map { "$dir/$_" } @files;
    my $raw = '';
    if (open(my $mh, '-|', '/usr/bin/mdls', '-name', 'kMDItemDurationSeconds', '-raw', @paths)) {
        local $/;
        $raw = <$mh>;
        close $mh;
    }
    if (defined $raw && length $raw) {
        my @vals = split /\x00/, $raw, -1;
        # 数量对不上就整体放弃 —— 错位比没有更糟（会把第 3 集的时长贴到第 4 集头上）
        @vals = () unless @vals == @files || @vals == @files + 1;
        for my $i (0 .. $#files) {
            my $s = defined $vals[$i] ? $vals[$i] : '';
            next unless $s =~ /^([0-9]+(?:\.[0-9]+)?)$/;
            $dur[$i] = dstr($1 + 0);
        }
    }
}

# ── 媒体探测：给「每一集」都跑一遍，不只是用户双击的那一片 ──
# ffmpeg 只读文件头就退出。
# 返回 JSON 字符串（页面里统一成 info 对象），读不到给 'null'，界面显示横线。
my $FFMPEG = '';
for my $c ('/Users/roxwang/.local/bin/ffmpeg', '/opt/homebrew/bin/ffmpeg', '/usr/local/bin/ffmpeg') {
    if (-x $c) { $FFMPEG = $c; last; }
}
sub ctOf { my $f = shift; return lc($1) if $f =~ /\.([^.\/]+)$/; return ''; }

sub parseInfo {
    my ($raw, $path) = @_;
    $raw = '' unless defined $raw;
    my ($vc, $w, $h, $fps, $ac, $sr, $ch) = ('', '', '', '', '', '', '');
    $vc = $1 if $raw =~ /Video:\s*([A-Za-z0-9_]+)/;
    ($w, $h) = ($1, $2) if $raw =~ /Video:.*?,\s*(\d{2,5})x(\d{2,5})/;
    $fps = $1 if $raw =~ /([\d.]+)\s*fps/;
    $ac  = $1 if $raw =~ /Audio:\s*([A-Za-z0-9_]+)/;
    $sr  = $1 if $raw =~ /Audio:.*?,\s*(\d+)\s*Hz/i;
    $ch  = $1 if $raw =~ /Audio:.*?Hz,\s*([A-Za-z0-9. ]+?)\s*,/i;
    my $durS = '';
    $durS = sprintf('%d:%02d', $2 + $1 * 60, $3) if $raw =~ /Duration:\s*(\d+):(\d+):(\d+)/;
    my $srF = (defined $sr && $sr =~ /^\d+$/ && $sr >= 1000) ? sprintf('%.1f kHz', $sr / 1000) : $sr;
    $ch = ucfirst(lc($ch)) if defined $ch && $ch =~ /^(mono|stereo)$/i;
    return 'null' if $w eq '' && $ac eq '';
    return '{"vc":"' . jesc($vc) . '","w":"' . jesc($w) . '","h":"' . jesc($h)
          . '","fps":"' . jesc($fps) . '","ac":"' . jesc($ac) . '","sr":"' . jesc($srF)
          . '","ch":"' . jesc($ch) . '","dur":"' . jesc($durS)
          . '","f":"' . jesc(uc(ctOf($path))) . '"}';
}

# ── 并行探测 ──
# 这一步在「双击视频 → 窗口出现」之间，是同步的。以前一集接一集串行跑，
# 几十集零点几秒还行，几百集的文件夹要等三四秒窗口才出来。
# 现在一批最多 16 个 ffmpeg 同时跑，跑完一批再下一批：每批基本就是一个进程启动的时间。
# 结果顺序和传入顺序一一对应，不回来就保持 'null'。
sub probeAll {
    my @paths = @_;
    my @res = ('null') x scalar(@paths);
    return @res if $FFMPEG eq '' || !@paths;
    my $batch = 16;
    for (my $i = 0; $i < @paths; $i += $batch) {
        my $end = $i + $batch - 1;
        $end = $#paths if $end > $#paths;
        my @jobs = ();
        for my $j ($i .. $end) {
            my $q = $paths[$j];
            $q =~ s/'/'\\''/g;                      # 路径里有单引号也不会把 shell 搞崩
            my $pid = open(my $fh, '-|', '/bin/sh', '-c', "$FFMPEG -hide_banner -i '$q' 2>&1 </dev/null");
            next unless defined $pid && $pid;
            push @jobs, [$j, $fh];                 # 先把这一批全部点火
        }
        for my $job (@jobs) {                       # 再逐个收输出
            my ($j, $fh) = @$job;
            local $/;
            my $raw = <$fh>;
            close($fh);
            $res[$j] = parseInfo($raw, $paths[$j]);
        }
    }
    return @res;
}

# ── 字幕编码 ──
# 老字幕站下载的中文字幕大多是 GBK / GB18030，直接嵌进页面就是满屏乱码。
# 先验一下是不是合法 UTF-8，不是就交给系统的 iconv 按 GB18030 转一遍；转不动就原样保留。
sub toUtf8 {
    my ($path, $t) = @_;
    return $t unless defined $t && length $t;
    $t =~ s/^\xEF\xBB\xBF//;
    my $probe = $t;
    return $t if utf8::decode($probe);            # 本来就是合法 UTF-8
    my $q = $path;
    $q =~ s/'/'\\''/g;
    my $out = '';
    if (open(my $ch, '-|', "/usr/bin/iconv -f GB18030 -t UTF-8 '$q' 2>/dev/null")) {
        local $/;
        $out = <$ch>;
        $out = '' unless defined $out;
        close($ch);
    }
    return (length $out && $? == 0) ? $out : $t;
}

my $SUB_ONE  = 300 * 1024;               # 单个字幕上限 300 KB
my $SUB_ALL  = 6 * 1024 * 1024;          # 所有字幕加起来上限 6 MB
my $subTotal = 0;
my @items;

# 全部一起探测（并行，见 probeAll）。先记下主片是哪一条：
# 它的编码决定要不要重封装，重封装的产物也要回填到列表里它自己那一条上。
my @paths = map { "$dir/$_" } @files;
my @info  = probeAll(@paths);
my $ci = -1;
for my $i (0 .. $#files) {
    if ($paths[$i] eq $video) { $ci = $i; last; }
}
my $VCODEC = '';
$VCODEC = lc($1) if $ci >= 0 && $info[$ci] =~ /"vc":"([^"]*)"/;

# ── 重封装要先于建列表跑完：主片那一条的 u 要换成重封装后的地址 ──
# （remux 定义在下面，具名子程序不受先后影响）
my $REMUXED = '';        # 主片重封装出来的临时文件；空 = 没重封装（直接播原文件）
if (!$blocked) {
    my $ct = ctOf($video);
    # 编码本身 Chrome 也不认（MPEG-2 / VC-1 这类）→ 换盒子没意义，别浪费时间
    if ($ct ne '' && !$OKCT{$ct} && ($VCODEC eq '' || $OKVC{$VCODEC})) {
        # 路径做 hash：同一部片重复开复用同一份，不同片互不干扰。$TMPDIR 重启自动清。
        my $dirOut = ($ENV{TMPDIR} || '/tmp') . '/Mira/remux/' . substr(md5_hex($video), 0, 12);
        $REMUXED = remux($video, $dirOut);
    }
}

for my $i (0 .. $#files) {
    my $name = $files[$i];
    my $path = $paths[$i];
    (my $base = $path) =~ s/\.[^.\/]+$//;

    # ── 字幕：每个视频最多挂两条 —— 主字幕 + 辅字幕（跟 IINA 一样的两条轨）──
    #    以前这里只取第一条就 last 了，于是辅字幕永远是空的，
    #    用户只能手动再载入一次 —— 那不叫"主辅双字幕"。
    #    顺序按中文用户的习惯排：双语 → 简中 → 同名 → 英文 → vtt/ass/ssa。
    #    取到第一条当主，第二条当辅。
    my (@subTxt, @subName);
    for my $cand ("$base.dual.srt", "$base.zh-Hans.srt", "$base.zh.srt", "$base.srt",
                  "$base.en.srt", "$base.eng.srt", "$base.vtt", "$base.ass", "$base.ssa") {
        last if @subTxt >= 2;
        next unless -f $cand;
        my $sz = -s $cand;
        next if !defined $sz || $sz <= 0 || $sz > $SUB_ONE || $subTotal + $sz > $SUB_ALL;
        my $txt = '';
        if (open(my $sh, '<:raw', $cand)) { local $/; $txt = <$sh>; close $sh; }
        next unless defined $txt && length $txt;
        $txt =~ s/\r//g;
        $txt = toUtf8($cand, $txt);              # GBK / GB18030 → UTF-8，不然页面上是乱码
        $sz = length $txt;                       # 转码后字节数会变，按转完的记
        next if $sz > $SUB_ONE || $subTotal + $sz > $SUB_ALL;
        push @subTxt, jesc($txt);
        my $nm = $cand;
        $nm =~ s{.*/}{};                      # 字幕轨在列表里显示它自己的文件名
        $nm =~ s/\.(?:srt|vtt|ass|ssa)$//i;   # 只脱掉扩展名，语言标记留着（X.en / X.zh-Hans）
        push @subName, $nm;
        $subTotal += $sz;
    }
    my $sub  = defined $subTxt[0]  ? $subTxt[0]  : '';
    my $sn   = defined $subName[0] ? $subName[0] : '';
    my $sub2 = defined $subTxt[1]  ? $subTxt[1]  : '';
    my $sn2  = defined $subName[1] ? $subName[1] : '';

    # 每集自己的完整媒体信息：编码 / 分辨率 / 帧率 / 音轨 / 体积 / 时长 / 容器。
    # 关键：对这一集本身跑 ffmpeg，不是拿主片那一份套所有集 —— 那正是「切集后详情变空」的根因。
    my $zs  = szstr(-s $path);
    my $inf = $info[$i];

    # k = 稳定记忆键（永远是原文件的 file:// 地址），u = 实际交给 <video> 的地址。
    # 主片被重封装过的话 u 是 $TMPDIR 里的临时文件：那个路径重启就变，拿它当记忆键的话
    # 播放记录每次开机都成一条指向死路径的新记录，主页上同一集越积越多。
    # 另外 u 对不上 __CAST__ 时页面找不到「当前是第几集」→ ⌘→ 跳错集、当前集不高亮。
    my $origUrl = 'file://' . uesc($path);
    my $u = $origUrl;
    if ($i == $ci && $REMUXED ne '') { $u = 'file://' . uesc($REMUXED); }

    push @items, '{"u":"' . $u . '","k":"' . $origUrl . '","n":"' . jesc($name) . '","s":"' . $sub
               . '","sn":"' . jesc($sn) . '","s2":"' . $sub2
               . '","sn2":"' . jesc($sn2) . '","d":"' . (defined $dur[$i] ? $dur[$i] : '')
               . '","z":"' . jesc($zs) . '","f":"' . jesc(uc(ctOf($path)))
               . '","info":' . $inf . '}';
}

my $json = '[' . join(',', @items) . ']';
my $cur  = 'file://' . uesc($video);
$cur     = 'file://' . uesc($REMUXED) if $REMUXED ne '';

# ── 主片媒体信息：和列表每一集用的是同一份 parseInfo 结果，结构完全一致 ──
# 保留 __CAST_INFO__ 只为兼容老逻辑；页面现在以 LIST[i].info 为唯一准绳。
my $INFO = $ci >= 0 ? $info[$ci] : (probeAll($video))[0];

# ── 重封装：Chrome 不认这个盒子（TS / AVI / WMV / FLV…）就换个 MP4 的盒子 ──
# -c copy = 音视频原样搬过去，**不重新编码**，画质音质一点不掉
# 产物放在 $TMPDIR 里，永远只有一个，重启自动清

sub remux {
    my ($src, $outdir) = @_;
    my $ff = '';
    for my $c ('/Users/roxwang/.local/bin/ffmpeg', '/opt/homebrew/bin/ffmpeg', '/usr/local/bin/ffmpeg') {
        if (-x $c) { $ff = $c; last; }
    }
    return '' unless $ff ne '';

    my $sz = -s $src;
    return '' if !defined $sz || $sz <= 0 || $sz > 3221225472;   # 超过 3 GB 就不折腾硬盘

    # 只清自己的产物，别把整个 remux 目录端掉：
    # 以前所有 TS 共用 $TMPDIR/Mira/remux/remux.mp4，先后开两部会互相覆盖，
    # 前一个窗口刷新就被拽到后一部 —— 每部片一个独立子目录就没这事了。
    system('/bin/mkdir', '-p', $outdir);
    system('/bin/rm', '-f', $outdir . '/remux.mp4');
    my $dst = $outdir . '/remux.mp4';

    my $q = $src;  $q =~ s/'/'\\''/g;
    my $d = $dst;  $d =~ s/'/'\\''/g;
    # 字幕搬不过 MP4 就丢掉，别让整条命令失败（画面声音才是主体）
    system('/bin/sh', '-c',
        "$ff -nostdin -hide_banner -loglevel error -y -i '$q' -map 0:v:0 -map 0:a:0? "
      . "-c:v copy -c:a copy -movflags +faststart '$d' </dev/null 2>/dev/null");
    return (-s $dst) ? $dst : '';
}

# 换盒子也救不了的（比如 MPEG-2 / VC-1 这种 Chrome 根本没带解码器）：
# 就还是给它原始文件，页面会明确提示"这个格式放不了"，不装作能播。

# 抽屉表头上显示文件夹名
if ($blocked) { print "BLOCKED\n"; }

my $folder = $dir;
$folder =~ s{/+$}{};
$folder =~ s{.*/}{};

my $inject = '<script>window.__CAST__="' . $cur . '";window.__CAST_LIST__=' . $json
           . ';window.__CAST_BLOCKED__=' . $blocked . ';window.__CAST_FOLDER__="' . jesc($folder) . '";window.__CAST_INFO__=' . $INFO
           . ';window.CAST_BOOT&&window.CAST_BOOT();</'
           . 'script>';

substr($html, $pos, length($marker), $inject);

open(my $ofh, '>:raw', $out) or die "cannot write out\n";
print $ofh $html;
close $ofh;

exit 0;
