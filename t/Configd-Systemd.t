#!perl
use 5.034;

use strict;
use warnings FATAL => 'all';
use re '/aa';

=head1 NAME

t/Configd-Systemd.t - asking systemd-analyze what systemd loads for a unit, and
reading its answer

=cut

use Test::More;
use Test::Fatal qw{exception};
use Test::MockModule;
use File::Temp qw{tempdir};

use FindBin::libs;

use Configd::Language();
use Configd::Systemd();

# A systemd-analyze that says how it was called, first in the PATH.
sub fake_analyze {
    my ($exit) = @_;
    my $dir = tempdir( CLEANUP => 1 );
    Configd::Language::spew( "$dir/systemd-analyze", <<"SH", 0o755 );
#!/bin/sh
echo "argv: \$*"
echo "colors: \$SYSTEMD_COLORS urlify: \$SYSTEMD_URLIFY"
exit $exit
SH
    return $dir;
}

subtest 'cat_config asks systemd-analyze, under the root when there is one' => sub {
    local $ENV{PATH} = fake_analyze(0) . ":$ENV{PATH}";

    my $asked = qr{cat-config[ ]systemd/system/bogus[.]service}sx;

    my $out = Configd::Systemd->new( root => '/bogus/root/' )->cat_config('bogus.service');
    like( $out, qr{^argv:[ ]--no-pager[ ]--root=/bogus/root[ ]$asked$}msx, 'the unit under the root' );
    like( $out, qr/^colors:[ ]0[ ]urlify:[ ]0$/msx,                        'with no escapes in the text' );

    $out = Configd::Systemd->new()->cat_config('bogus.service');
    like( $out, qr{^argv:[ ]--no-pager[ ]$asked$}msx, 'and the running system without one' );

    local $ENV{PATH} = fake_analyze(3) . ":$ENV{PATH}";
    like(
        exception { Configd::Systemd->new()->cat_config('bogus.service') },
        qr/failed:[ ]exit[ ]3/sx, 'an exit other than zero is an error, not an empty unit'
    );

    local $ENV{PATH} = tempdir( CLEANUP => 1 );
    my $pid   = $$;
    my $error = exception { Configd::Systemd->new()->cat_config('bogus.service') };
    exit 0 if $$ != $pid;    # a child that ran on past a failed exec, which the assertion below reports
    like( $error, qr/Could[ ]not[ ]run[ ]systemd-analyze/sx, 'a systemd-analyze that is not there is an error of this process' );
};

# What systemd-analyze 255 printed for a root holding a unit and two drop-ins.
my $FOUND = <<'OUT';
# /bogus/root/usr/lib/systemd/system/bogus.service
[Unit]
Description=Bogus
# /bogus/comment that is not a file

[Service]
ExecStartPre=/bogus/first
ExecStartPre=-/bogus/second \
    --continued
ExecStart=/bogus/start
ExecReload=/bogus/reload $MAINPID
# ExecReload=/bogus/commented

[Install]
WantedBy=multi-user.target

# /bogus/root/usr/lib/systemd/system/bogus.service.d/05-package.conf
[Service]
ExecStartPre=/bogus/package

# /bogus/root/etc/systemd/system/bogus.service.d/20-local.conf
[Service]
ExecStart=
ExecStart=/bogus/local
OUT

my $mock = Test::MockModule->new( 'Configd::Systemd', no_auto => 1 );
my %answer;
$mock->redefine( cat_config => sub { my ( $self, $name ) = @_; return $answer{$name} } );

subtest 'unit is the unit file and its drop-ins, in the order printed' => sub {
    %answer = (
        'bogus.service'   => $FOUND,
        'missing.service' => "# Main configuration file systemd/system/missing.service not found\n",
        'linked.service'  => "# /bogus/root/etc/systemd/system/linked.service -> /bogus/root/usr/lib/systemd/system/real.service\n[Service]\nExecStart=/bogus/linked\n",
    );
    my $systemd = Configd::Systemd->new( root => '/bogus/root' );

    my $unit = $systemd->unit('bogus.service');
    is( $unit->{file}{path}, '/bogus/root/usr/lib/systemd/system/bogus.service', 'the unit file' );
    like( $unit->{file}{text}, qr{^[\#][ ]/bogus/comment[ ]that[ ]is[ ]not[ ]a[ ]file$}msx, 'with a comment that looks like a path still in it' );
    is_deeply(
        [ map { $_->{path} } @{ $unit->{dropins} } ],
        [ '/bogus/root/usr/lib/systemd/system/bogus.service.d/05-package.conf', '/bogus/root/etc/systemd/system/bogus.service.d/20-local.conf' ],
        'and its drop-ins, in the order that systemd reads them'
    );

    ok( $systemd->has_unit('bogus.service'),    'a unit that is there is found' );
    ok( !$systemd->has_unit('missing.service'), 'one that is not is not' );

    # systemd 259 names a file reached through a link by both names.
    is( $systemd->unit('linked.service')->{file}{text}, "[Service]\nExecStart=/bogus/linked\n", 'a unit reached through a link' );
};

subtest 'commands are what the unit and its drop-ins say, in order' => sub {
    %answer = (
        'bogus.service'   => $FOUND,
        'missing.service' => "# Main configuration file systemd/system/missing.service not found\n",
    );
    my $systemd = Configd::Systemd->new( root => '/bogus/root' );

    is_deeply(
        [ $systemd->commands( 'bogus.service', 'ExecStartPre' ) ],
        [ '/bogus/first', '-/bogus/second --continued', '/bogus/package' ],
        'each line of [Service] in order, a continued line joined, and the drop-ins after the unit'
    );
    is_deeply(
        [ $systemd->commands( 'bogus.service', 'ExecReload' ) ],
        ['/bogus/reload $MAINPID'],
        'nothing from a comment'
    );
    is_deeply(
        [ $systemd->commands( 'bogus.service', 'ExecStart' ) ],
        ['/bogus/local'],
        'an empty assignment throws away what came before it'
    );
    is_deeply( [ $systemd->commands( 'bogus.service',   'Description' ) ], [], 'nothing from another section' );
    is_deeply( [ $systemd->commands( 'missing.service', 'ExecStart' ) ],   [], 'and nothing for a unit that is not there' );

    is_deeply(
        [ $systemd->commands(qw{bogus.service ExecStart 20-local.conf}) ],
        ['/bogus/start'], 'only the drop-ins whose names sort before the one named'
    );
    is_deeply(
        [ $systemd->commands(qw{bogus.service ExecStartPre 05-package.conf}) ],
        [ '/bogus/first', '-/bogus/second --continued' ], 'which can be none of them'
    );
};

done_testing();
