use strict;
use warnings;
use DBI;
use DBD::SQLite::Constants qw(:file_open);
use File::Find;
use File::Temp qw(tempdir tempfile);
use File::Basename qw(dirname);
use Getopt::Long qw(GetOptions :config no_auto_abbrev no_ignore_case);
use JSON::PP qw(decode_json encode_json);

my ($to, $apply, $sqlite_home, $help);
my $usage = "Usage: perl migrate-sessions.pl --to PROVIDER [--sqlite-home DIRECTORY] [--apply]\n";
GetOptions('to=s' => \$to, 'apply' => \$apply, 'sqlite-home=s' => \$sqlite_home, 'help' => \$help)
    or die $usage;
if ($help) { print $usage; exit 0 }
die $usage if @ARGV || !defined($to) || $to !~ /\A[a-zA-Z0-9._-]+\z/ || $to eq 'openai';

umask 0077;
my $home = $ENV{CODEX_HOME} || "$ENV{HOME}/.codex";
$home =~ s{/+\z}{};
die "Use an absolute Codex home.\n" unless $home =~ m{\A/};
if (!defined($sqlite_home) && -e "$home/config.toml") {
    open my $config, '<', "$home/config.toml" or die "Cannot open config.toml.\n";
    while (<$config>) {
        die "Pass the sqlite_home directory from config.toml with --sqlite-home.\n" if /^\s*sqlite_home\s*=/;
    }
}
my $db_path = ($sqlite_home || $ENV{CODEX_SQLITE_HOME} || $home) . '/state_5.sqlite';
die "Missing state_5.sqlite. Check CODEX_HOME and --sqlite-home.\n" unless -f $db_path;
die "Unsupported database path.\n" if $db_path =~ /;/ || -l $db_path;
my $db = DBI->connect("dbi:SQLite:dbname=$db_path", '', '', {
    RaiseError => 1, PrintError => 0, AutoCommit => 1,
    sqlite_open_flags => $apply ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY,
    sqlite_use_immediate_transaction => $apply ? 1 : 0,
});
$db->sqlite_busy_timeout(0);

sub header {
    my ($line) = @_;
    $line =~ s/\A\xef\xbb\xbf//;
    my $record = eval { decode_json($line) };
    die "Invalid session header.\n" unless ref($record) eq 'HASH';
    return $record;
}

sub changed_header {
    my ($line) = @_;
    my $count = $line =~ s/("model_provider"\s*:\s*)"openai"/$1"$to"/g;
    die "Ambiguous provider field.\n" unless $count == 1 && header($line)->{payload}{model_provider} eq $to;
    return $line;
}

my (@changes, %seen);
my $lookup = $db->prepare('SELECT model_provider, rollout_path FROM threads WHERE id=?');
my @roots = grep { -d } ("$home/sessions", "$home/archived_sessions");
die "No session directory found.\n" unless @roots;
$db->begin_work;
my ($remaining) = $db->selectrow_array("SELECT count(*) FROM threads WHERE model_provider='openai'");
sub inspect_file {
    my $file = $File::Find::name;
    die "Linked session path found.\n" if -l $file;
    die "Compressed sessions found. Nothing was changed.\n" if $file =~ /\.jsonl\.zst\z/;
    return unless -f $file && $file =~ /\.jsonl\z/;
    open my $src, '<:raw', $file or die "Cannot read session.\n";
    my $line = <$src>;
    return unless defined $line;
    my $record = header($line);
    return unless ($record->{type} // '') eq 'session_meta';
    my ($id, $provider) = @{$record->{payload}}{qw(id model_provider)};
    die "Invalid thread ID.\n" unless defined($id) && $id =~ /\A[a-zA-Z0-9_-]+\z/;
    my ($stored, $path) = $db->selectrow_array($lookup, undef, $id);
    return if ($provider // '') ne 'openai' && ($stored // '') ne 'openai';
    die "Duplicate thread ID.\n" if $seen{$id}++;
    for ($stored, $provider) {
        die "Missing thread or conflicting provider.\n" unless defined && ($_ eq 'openai' || $_ eq $to);
    }
    die "Session path differs from the index.\n" unless $path eq $file;
    $remaining-- if $stored eq 'openai';
    changed_header($line) if $provider eq 'openai';
    push @changes, {id => $id, path => $file, stored => $stored, provider => $provider,
                    stamp => join(':', (stat $src)[0,1,7,9])};
}

find({no_chdir => 1, wanted => \&inspect_file}, @roots);
die "Missing session files for $remaining openai threads.\n" if $remaining;
print "openai -> $to : ", scalar(@changes), " sessions\n";
if (!$apply || !@changes) {
    $db->rollback;
    print "Preview only. No sessions changed.\n" unless $apply;
    exit 0;
}

my $backup = tempdir('provider-backup-XXXXXXXX', DIR => $home);
print "Backup: $backup\n";
open my $index, '>:raw', "$backup/threads.json" or die "Cannot save provider index.\n";
print {$index} encode_json(\@changes) or die "Cannot write provider index.\n";
close $index or die "Cannot save provider index.\n";

my $ok = eval {
    local $SIG{INT} = local $SIG{TERM} = sub { die "Migration interrupted.\n" };
    for my $item (@changes) {
        my ($file, $id) = @$item{qw(path id)};
        if ($item->{provider} eq 'openai') {
            open my $src, '<:raw', $file or die "Cannot read session.\n";
            my ($dst, $tmp) = tempfile(DIR => dirname($file));
            $item->{temp} = $tmp;
            my $first = <$src>;
            print {$dst} changed_header($first) or die "Cannot write header.\n";
            while (1) {
                my $n = read $src, my $buffer, 1024 * 1024;
                die "Cannot read session.\n" unless defined $n;
                last unless $n;
                print {$dst} $buffer or die "Cannot write session.\n";
            }
            close $dst or die "Cannot finish session file.\n";
        }
        $db->do("UPDATE threads SET model_provider=? WHERE id=? AND model_provider='openai'", undef, $to, $id)
            if $item->{stored} eq 'openai';
    }
    for my $item (@changes) {
        my ($file, $id) = @$item{qw(path id)};
        my ($stored) = $db->selectrow_array($lookup, undef, $id);
        die "Database verification failed.\n" unless $stored eq $to;
        die "Session changed during migration.\n" unless $item->{stamp} eq join(':', (stat $file)[0,1,7,9]);
        if ($item->{temp}) {
            my $original = "$backup/thread-$id.jsonl";
            link $file, $original or die "Cannot back up session.\n";
            $item->{backup} = $original;
            rename $item->{temp}, $file or die "Cannot replace session.\n";
        }
        open my $check, '<:raw', $file or die "Cannot verify session.\n";
        my $first = <$check>;
        my $payload = header($first)->{payload};
        die "Session verification failed.\n" unless $payload->{id} eq $id && $payload->{model_provider} eq $to;
    }
    $db->commit;
    1;
};
if (!$ok) {
    my $error = $@;
    for my $item (@changes) {
        if ($item->{backup}) {
            rename $item->{backup}, $item->{path} or warn "Restore failed. Check $backup.\n";
        }
        unlink $item->{temp} if $item->{temp} && -e $item->{temp};
    }
    $db->rollback if !$db->{AutoCommit};
    die $error;
}
print "Migration verified.\n";
