#!perl
use 5.034;

use strict;
use warnings FATAL => 'all';
use re '/aa';

=head1 NAME

t/Configd.t - adopting a file, generating it from its fragments, wrapping the
service and handing it all back

=cut

use Test::More;
use Test::Fatal qw{exception};
use Capture::Tiny();
use File::Temp();
use File::Path();

use FindBin::libs;

use Test::Configd qw{scratch fragment postfix_unit postfix_template};

use Configd();
use Configd::Unit();
use Configd::Language();
use Configd::Language::opendkim();     ## no critic (ProhibitUnusedImports)
use Configd::Language::opendmarc();    ## no critic (ProhibitUnusedImports)
use Configd::Language::redis();        ## no critic (ProhibitUnusedImports)

subtest 'adopting a file keeps what was in it' => sub {
    my $root = scratch();
    my $was  = Configd::Language::slurp("$root/etc/postfix/main.cf");

    my $result = Configd->adopt( 'postfix', root => $root );

    is_deeply( $result->{adopted}, [ '/etc/postfix/main.cf', '/etc/postfix/master.cf' ], 'both files' );

    # The distribution's defaults, and whatever the administrator had done, are
    # the first fragment.  Anything else and adopting a working mail server
    # would silently reset it.
    is( Configd::Language::slurp("$root/etc/postfix/main.cf.d/00-original"), $was, 'as 00-original, byte for byte' );

    my $generated = Configd::Language::slurp("$root/etc/postfix/main.cf");
    like( $generated, qr/^myhostname[ ]=[ ]mail[.]example[.]com$/msx, 'and the generated file still says what it said' );
    like( $generated, qr/Generated[ ]by[ ]configd/sx,                 'with a header saying not to edit it' );
    like( $generated, qr{/etc/postfix/main[.]cf[.]d}sx,               'and where to edit instead' );
};

subtest 'comments stay in the fragment they were written in' => sub {
    my $root = scratch();
    Configd->adopt( 'postfix', root => $root );

    # A comment is anchored to the setting below it.  Once several fragments
    # have had their say there may be no such setting any more, and reproducing
    # the distribution's paragraph above a value that has since been replaced
    # tells the reader something untrue.
    my $generated = Configd::Language::slurp("$root/etc/postfix/main.cf");
    unlike( $generated, qr/main[.]cf[.]dist/sx, 'the stock commentary is not carried into the generated file' );

    like(
        Configd::Language::slurp("$root/etc/postfix/main.cf.d/00-original"),
        qr/main[.]cf[.]dist/sx,
        'it is kept in 00-original, where it still describes what is around it'
    );

    like( $generated, qr/those[ ]stay[ ]in[ ]the/sx, 'and the header says where it went' );
};

subtest 'a second domain adds to the first rather than replacing it' => sub {
    my $root = scratch();
    Configd->adopt( 'postfix', root => $root );

    fragment( $root, 'main.cf', '50-first.example.com.cf',  "mydestination = first.example.com\n" );
    fragment( $root, 'main.cf', '50-second.example.com.cf', "mydestination = second.example.com\n" );
    Configd->build( 'postfix', root => $root );

    my ($destination) = Configd::Language::slurp("$root/etc/postfix/main.cf") =~ m/^mydestination[ ]=[ ](.*)$/msx;

    like( $destination, qr/[\$]myhostname/sx,         'what postfix shipped is still there' );
    like( $destination, qr/first[.]example[.]com/sx,  'and the first domain' );
    like( $destination, qr/second[.]example[.]com/sx, 'and the second' );
};

subtest 'adopting twice does not double anything' => sub {

    # The mistake to avoid: taking the file we generated last time and making it
    # the first fragment, which would duplicate every setting in it and grow the
    # file every run.
    my $root = scratch();
    Configd->adopt( 'postfix', root => $root );
    my $once = Configd::Language::slurp("$root/etc/postfix/main.cf");

    Configd->adopt( 'postfix', root => $root );
    my $twice = Configd::Language::slurp("$root/etc/postfix/main.cf");

    is( $twice,                                          $once, 'the generated file is the same' );
    is( scalar( () = $twice =~ m/^myhostname[ ]=/msxg ), 1,     'and says myhostname exactly once' );
};

subtest 'building again when nothing changed touches nothing' => sub {

    # The unit runs this on every start and reload, so a build that always
    # rewrites would churn mtimes and defeat anything watching the file.
    my $root = scratch();
    Configd->adopt( 'postfix', root => $root );

    my @changed = Configd->build( 'postfix', root => $root );
    is_deeply( \@changed, [], 'nothing reported as changed' );

    fragment( $root, 'main.cf', '50-new.cf', "mydestination = new.example.com\n" );
    @changed = Configd->build( 'postfix', root => $root );
    is_deeply( \@changed, ['/etc/postfix/main.cf'], 'and the file that changed is named when one does' );
};

subtest 'the leavings of editors and package managers are not configuration' => sub {
    my $root = scratch();
    Configd->adopt( 'postfix', root => $root );

    fragment( $root, 'main.cf', '50-real.cf',         "mydestination = real.example.com\n" );
    fragment( $root, 'main.cf', '50-real.cf.bak',     "mydestination = stale.example.com\n" );
    fragment( $root, 'main.cf', '50-old.cf.disabled', "mydestination = disabled.example.com\n" );
    fragment( $root, 'main.cf', '50-emacs.cf~',       "mydestination = emacs.example.com\n" );
    fragment( $root, 'main.cf', '.hidden.cf',         "mydestination = hidden.example.com\n" );
    fragment( $root, 'main.cf', '50-apt.cf.dpkg-old', "mydestination = apt.example.com\n" );
    Configd->build( 'postfix', root => $root );

    my ($destination) = Configd::Language::slurp("$root/etc/postfix/main.cf") =~ m/^mydestination[ ]=[ ](.*)$/msx;
    like( $destination, qr/real[.]example[.]com/sx, 'the fragment is used' );

    foreach my $ignored (qw{stale disabled emacs hidden apt}) {
        unlike( $destination, qr/\Q$ignored\E[.]example[.]com/sx, "and $ignored.example.com is not" );
    }
};

subtest 'a file keeps the permissions it had' => sub {
    my $root = scratch();

    # The mail recipe chmods master.cf to 0600 on purpose.  A rename puts the
    # temporary file's own permissions on the target, so regenerating it would
    # hand that back to 0644 -- a loosening nobody would go looking for, done by
    # something advertised as only rewriting a file.
    Configd->adopt( 'postfix', root => $root );

    is( ( stat "$root/etc/postfix/master.cf" )[2] & 0o7777, 0o600, 'master.cf is still 0600 after adopting' );
    is( ( stat "$root/etc/postfix/main.cf" )[2] & 0o7777,   0o644, 'and main.cf is still 0644' );

    fragment( $root, 'master.cf', '50-more.cf', "submission inet n - y - - smtpd\n" );
    Configd->build( 'postfix', root => $root );
    is( ( stat "$root/etc/postfix/master.cf" )[2] & 0o7777, 0o600, 'and after rebuilding it' );

    # And on the way back out.  release writes through the same temporary file,
    # which File::Temp makes 0600 -- so releasing a 0644 main.cf handed it back
    # tightened, which is the sort of thing found by looking at a real machine
    # rather than by looking at this test.
    Configd->release( 'postfix', root => $root );
    is( ( stat "$root/etc/postfix/main.cf" )[2] & 0o7777,   0o644, 'main.cf is 0644 again after releasing' );
    is( ( stat "$root/etc/postfix/master.cf" )[2] & 0o7777, 0o600, 'and master.cf is still 0600' );
};

subtest 'a file created from nothing gets the owner its language names' => sub {
    my $root = scratch();

    # The case that matters: a service running as its own user, owning its own
    # config.  Recreated as root it does not lose a setting -- opendkim and
    # opendmarc cannot read the file at all, and do not start.
    my ($file) = Configd->language( 'opendmarc', root => $root )->files();
    is( $file->{owner}, 'opendmarc:opendmarc', 'opendmarc names its own account' );

    ($file) = Configd->language( 'opendkim', root => $root )->files();
    is( $file->{owner}, 'opendkim:opendkim', 'and so does opendkim' );

    ($file) = Configd->language( 'redis', root => $root )->files();
    is( $file->{owner}, 'root:redis', 'redis.conf is root:redis, the way the package ships it' );

    # Every language has to answer this, because the field did nothing at all
    # until a guest turned up where it mattered.
    foreach my $name ( Configd->languages() ) {
        foreach my $each ( Configd->language( $name, root => $root )->files() ) {
            ok( defined $each->{owner}, "$name says who owns $each->{path}" );
        }
    }

    # And the field has to be read, not just declared.  Chowning to an account
    # that does not exist here would need root, so this checks the parse and
    # that a missing account is not fatal -- building under --root for a guest
    # this machine is not is the normal case for that.
    my $made = "$root/etc/made-from-nothing.conf";
    is( Configd::Language::spew( $made, "x\n", 0o600, 'nosuchuser:nosuchgroup' ), $made, 'an unknown account is not an error' );
    is( ( stat $made )[2] & 0o7777,                                               0o600, 'and the mode asked for is applied' );

    my $kept = "$root/etc/postfix/main.cf";
    chmod 0o640, $kept;
    Configd::Language::spew( $kept, "y\n", 0o600, 'nosuchuser:nosuchgroup' );
    is( ( stat $kept )[2] & 0o7777, 0o640, 'a file that already existed keeps its mode, owner ignored' );
};

subtest 'the drop-in is what makes the file true' => sub {
    my $root = scratch();
    postfix_unit( $root, 'instances' );
    my $language = Configd->language( 'postfix', root => $root );
    my $unit     = Configd::Unit->new( language => $language, configd => '/usr/bin/configd' );

    ok( !$unit->installed(), 'nothing wrapped to begin with' );

    my @written = $unit->install();
    is_deeply( \@written, ["$root/etc/systemd/system/postfix\@.service.d/10-configd.conf"], 'one drop-in' );
    ok( $unit->installed(), 'and the service is wrapped' );

    my $dropin = Configd::Language::slurp( $written[0] );

    # Before it starts and before it reloads: those are the two moments the
    # daemon reads the file, and between them there is nothing to be stale.
    #
    # The leading + runs the command with full privileges, outside User=, the
    # namespace options and the seccomp filter.  Ubuntu 24.04's redis-server
    # unit sets NoExecPaths=/ with an ExecPaths that does not include
    # /usr/bin/configd, so without it systemd answers 203/EXEC and leaves redis
    # failed -- adopting a hardened service took that service down.
    like( $dropin, qr{^ExecStartPre=[+]/usr/bin/configd[ ]build[ ]postfix$}msx, 'rebuilt before the daemon starts' );
    like( $dropin, qr{^ExecReload=[+]/usr/bin/configd[ ]build[ ]postfix$}msx,   'and before it reloads' );

    # postfix.service is a oneshot whose ExecStart is /bin/true; the daemon that
    # reads main.cf is an instance of the template.
    like( $written[0], qr/postfix@[.]service[.]d/sx, 'on the templated unit, so every instance gets it' );

    # And the restart goes somewhere else, because systemctl refuses a template:
    # "Unit name postfix@.service is missing the instance name."  Getting this
    # wrong makes adopt report a failure after having done its job perfectly.
    is_deeply( [ $language->units() ],    ['postfix@.service'], 'the drop-in goes on the template' );
    is_deeply( [ $language->services() ], ['postfix.service'],  'and the restart goes to the unit that runs' );

    is_deeply( [ $unit->install() ], [], 'installing again writes nothing' );
};

subtest 'where postfix.service runs the daemon, the drop-in is on it' => sub {

    # Ubuntu 26.04.  postfix@-.service is no longer started, so the drop-in on
    # the template never ran, and the fragments were never merged.
    my $root = scratch();
    postfix_unit( $root, 'single' );
    my $language = Configd->language( 'postfix', root => $root );
    my $unit     = Configd::Unit->new( language => $language, configd => '/usr/bin/configd' );

    is_deeply(
        [ $unit->install() ], ["$root/etc/systemd/system/postfix.service.d/10-configd.conf"],
        'one drop-in, on postfix.service'
    );
    ok( !-e "$root/etc/systemd/system/postfix\@.service.d", 'and none on the template' );
    ok( $unit->installed(),                                 'and the service is wrapped' );
};

# The Exec lines of a drop-in, in the order systemd runs them.
sub exec_lines {
    my ($path) = @_;
    return grep { m/\AExec/sx } split m/\n/sx, Configd::Language::slurp($path);
}

subtest 'the build runs before postfix reads the file, where postfix.service runs it' => sub {

    # systemd appends a drop-in's ExecStartPre and ExecReload to the unit's, so
    # an appended build ran after `postfix reload` had signalled the master and
    # after `postfix check` had checked the file the build was about to replace.
    my $root = scratch();
    postfix_unit( $root, 'single' );
    my $unit = Configd::Unit->new( language => Configd->language( 'postfix', root => $root ) );

    my ($dropin) = $unit->install();
    is_deeply(
        [ exec_lines($dropin) ],
        [
            'ExecStartPre=',
            'ExecStartPre=+/usr/bin/configd build postfix',
            'ExecStartPre=+postfix check',
            'ExecReload=',
            'ExecReload=+/usr/bin/configd build postfix',
            'ExecReload=postfix reload',
        ],
        'each list reset, the build first, then what the package runs'
    );
};

subtest 'the build runs before postfix reads the file, where the daemon is an instance' => sub {
    my $root = scratch();
    postfix_unit( $root, 'instances' );
    postfix_template($root);
    my $unit = Configd::Unit->new( language => Configd->language( 'postfix', root => $root ) );

    my ($dropin) = $unit->install();
    is_deeply(
        [ exec_lines($dropin) ],
        [
            'ExecStartPre=',
            'ExecStartPre=+/usr/bin/configd build postfix',
            'ExecStartPre=/usr/lib/postfix/configure-instance.sh %i',
            'ExecReload=',
            'ExecReload=+/usr/bin/configd build postfix',
            'ExecReload=/usr/sbin/postmulti -i %i -p reload',
        ],
        'the commands of the template, after the build'
    );
};

subtest 'a drop-in that repeats an old command of the package is not in effect' => sub {
    my $root     = scratch();
    my $path     = postfix_unit( $root, 'single' );
    my $unit     = Configd::Unit->new( language => Configd->language( 'postfix', root => $root ) );
    my ($dropin) = $unit->install();

    # A package upgrade that changes a command leaves the copy in the drop-in
    # behind, and the copy is what systemd runs.
    Configd::Language::spew( $path, Configd::Language::slurp($path) =~ s/^ExecReload=postfix[ ]reload$/ExecReload=postfix reload -v/msxr );

    ok( !$unit->installed(), 'so the service does not count as wrapped' );
    is_deeply( [ $unit->install() ], [$dropin], 'and installing again rewrites it' );
    is_deeply(
        [ grep { m/\AExecReload=postfix/sx } exec_lines($dropin) ],
        ['ExecReload=postfix reload -v'], 'with the new command'
    );
    ok( $unit->installed(), 'and then it is wrapped' );
};

subtest 'adopting again after an upgrade takes the drop-in off the unit no longer used' => sub {
    my $root = scratch();
    postfix_unit( $root, 'instances' );
    postfix_template($root);
    Configd->adopt( 'postfix', root => $root );

    my $template = "$root/etc/systemd/system/postfix\@.service.d";
    Configd::Language::spew( "$template/50-local.conf", "[Service]\nEnvironment=BOGUS=1\n" );

    # An upgrade in place to 26.04 makes postfix.service the daemon.
    postfix_unit( $root, 'single' );
    my $result = Configd->adopt( 'postfix', root => $root );

    is_deeply( $result->{retired}, ["$template/10-configd.conf"], 'the drop-in on the template is removed' );
    ok( !-e "$template/10-configd.conf", 'and is gone' );
    ok( -e "$template/50-local.conf",    'and a drop-in of somebody else beside it is not' );
    is_deeply(
        $result->{dropins}, ["$root/etc/systemd/system/postfix.service.d/10-configd.conf"],
        'and the drop-in is on postfix.service'
    );
};

subtest 'releasing after an upgrade takes the drop-in off every unit' => sub {
    my $root = scratch();
    postfix_unit( $root, 'instances' );
    Configd->adopt( 'postfix', root => $root );
    postfix_unit( $root, 'single' );
    Configd::Unit->new( language => Configd->language( 'postfix', root => $root ) )->install();

    my $result = Configd->release( 'postfix', root => $root );

    is_deeply(
        [ sort @{ $result->{dropins} } ],
        [
            "$root/etc/systemd/system/postfix.service.d/10-configd.conf",
            "$root/etc/systemd/system/postfix\@.service.d/10-configd.conf",
        ],
        'the one on the template as well as the one in use'
    );
};

subtest 'a file of the same name that configd did not write is left alone' => sub {
    my $root = scratch();
    postfix_unit( $root, 'single' );

    my $theirs = "$root/etc/systemd/system/postfix\@.service.d/10-configd.conf";
    File::Path::make_path("$root/etc/systemd/system/postfix\@.service.d");
    Configd::Language::spew( $theirs, "[Service]\nEnvironment=BOGUS=1\n" );

    my $adopted = Configd->adopt( 'postfix', root => $root );
    is_deeply( $adopted->{retired}, [], 'adopt does not remove it' );

    my $released = Configd->release( 'postfix', root => $root );
    is_deeply( [ grep { $_ eq $theirs } @{ $released->{dropins} } ], [], 'nor does release' );
    ok( -e $theirs, 'and it is still there' );
};

subtest 'a copy of a secret file is as secret as the file' => sub {
    my $root = scratch();

    # 00-original is the file, so it needs the file's mode.  Falling through to
    # 0644 published redis.conf's requirepass, and opendkim.conf's key
    # locations, to every local user on any distro whose /etc/<package> can be
    # traversed.
    chmod 0o600, "$root/etc/postfix/master.cf";
    Configd->adopt( 'postfix', root => $root );

    is(
        ( stat "$root/etc/postfix/master.cf.d/00-original" )[2] & 0o7777,
        0o600, 'master.cf.d/00-original is 0600, like the file it copies'
    );
    is(
        ( stat "$root/etc/postfix/main.cf.d/00-original" )[2] & 0o7777,
        0o644, 'and main.cf.d/00-original is 0644, like the file it copies'
    );
};

subtest 'releasing puts the file back and lets go of the service' => sub {
    my $root = scratch();
    my $was  = Configd::Language::slurp("$root/etc/postfix/main.cf");

    Configd->adopt( 'postfix', root => $root );
    fragment( $root, 'main.cf', '50-domain.cf', "mydestination = domain.example.com\n" );
    Configd->build( 'postfix', root => $root );

    my $result = Configd->release( 'postfix', root => $root );

    is( Configd::Language::slurp("$root/etc/postfix/main.cf"), $was, 'the original file is back' );
    is_deeply( $result->{dropins}, ["$root/etc/systemd/system/postfix\@.service.d/10-configd.conf"], 'the drop-in is gone' );

    # Throwing the fragments away would mean a release followed by an adopt
    # loses everything anything ever added.
    ok( -f "$root/etc/postfix/main.cf.d/50-domain.cf", 'and the fragments are left alone' );    ## no critic (ValuesAndExpressions::ProhibitFiletest_f)
};

subtest 'status says whether this is actually in effect' => sub {
    my $root = scratch();

    my $before = Configd->status( 'postfix', root => $root );
    is( $before->{files}[0]{adopted}, 0, 'not adopted before adopting' );
    is( $before->{wrapped},           0, 'and not wrapped' );

    Configd->adopt( 'postfix', root => $root );
    fragment( $root, 'main.cf', '50-domain.cf', "mydestination = domain.example.com\n" );

    my $after = Configd->status( 'postfix', root => $root );
    is( $after->{files}[0]{adopted}, 1, 'adopted after' );
    is( $after->{wrapped},           1, 'and wrapped' );
    is_deeply(
        $after->{files}[0]{fragments},
        [ '00-original', '50-domain.cf' ],
        'listing the fragments in the order they are merged'
    );
};

subtest 'a new version from the package becomes the new 00-original' => sub {
    my $root = scratch();
    chmod 0o600, "$root/etc/postfix/main.cf";
    Configd->adopt( 'postfix', root => $root );
    my $dir = "$root/etc/postfix/main.cf.d";
    my $was = Configd::Language::slurp("$dir/00-original");
    fragment( $root, 'main.cf', '50-domain.cf', "mydestination = first.example.com\n" );

    # What dpkg does on an upgrade, because main.cf is no longer what it
    # installed.
    Configd::Language::spew( "$root/etc/postfix/main.cf.dpkg-dist", "myhostname = mail.example.com\nmydestination = \$myhostname, localhost\ncompatibility_level = 3.6\n" );

    my ( $err, @changed ) = Capture::Tiny::capture_stderr( sub { Configd->build( 'postfix', root => $root ) } );
    my $generated = Configd::Language::slurp("$root/etc/postfix/main.cf");
    like( $generated, qr/^compatibility_level[ ]=[ ]3[.]6$/msx,            'the generated file has what the new version added' );
    like( $generated, qr/^mydestination[ ]=[ ].*first[.]example[.]com/msx, 'and still what the fragments add to it' );
    ok( scalar( grep { $_ eq '/etc/postfix/main.cf' } @changed ), 'and the build says that it changed' );

    is( Configd::Language::slurp("$dir/00-original.dpkg-old"), $was, 'the old 00-original is kept beside it' );
    ok( !-e "$root/etc/postfix/main.cf.dpkg-dist", 'the file that dpkg left is taken, not copied' );
    is( ( stat "$dir/00-original" )[2] & 0o7777,          0o600, 'the new 00-original is as secret as the old one' );
    is( ( stat "$dir/00-original.dpkg-old" )[2] & 0o7777, 0o600, 'and so is the old one' );
    like( $err, qr{main[.]cf[.]dpkg-dist[ ]is[ ]the[ ]new[ ]00-original}sx, 'and it says so, for the journal' );

    my ( $quiet, @again ) = Capture::Tiny::capture_stderr( sub { Configd->build( 'postfix', root => $root ) } );
    is_deeply( \@again, [], 'the next build changes nothing' );
    is( $quiet, q{}, 'and says nothing' );

    # rpm names its two files differently.
    Configd::Language::spew( "$root/etc/postfix/main.cf.rpmnew", "myhostname = mail.example.com\n" );
    Capture::Tiny::capture_stderr( sub { Configd->build( 'postfix', root => $root ) } );
    is( Configd::Language::slurp("$dir/00-original"), "myhostname = mail.example.com\n", 'an .rpmnew is taken the same way' );
    ok( -e "$dir/00-original.rpmsave", 'and the one before it kept as .rpmsave' );
};

subtest 'a new version beside a file that is not adopted is left alone' => sub {
    my $root = scratch();
    Configd::Language::spew( "$root/etc/postfix/main.cf.dpkg-dist", "myhostname = new.example.com\n" );
    my $language = Configd->language( 'postfix', root => $root );
    my ($file) = grep { $_->{path} eq '/etc/postfix/main.cf' } $language->files();
    is_deeply( [ $language->take_package_update($file) ], [], 'nothing is taken' );
    ok( -e "$root/etc/postfix/main.cf.dpkg-dist", 'and the file stays for whoever adopts it, or for dpkg' );
};

subtest 'a language that is installed and does not load says why' => sub {
    my $lib = File::Temp::tempdir( CLEANUP => 1 );
    File::Path::make_path("$lib/Configd/Language");
    Configd::Language::spew( "$lib/Configd/Language/brokenlang.pm", "package Configd::Language::brokenlang;\nuse Bogus::Missing::Module;\n1;\n" );
    local @INC = ( $lib, @INC );

    my $error = exception { Configd->language('brokenlang') };
    $error //= q{};
    like( $error, qr/The[ ]language[ ]'brokenlang'[ ]does[ ]not[ ]load/sx, 'it says that the language is there and does not load' );
    like( $error, qr{Bogus/Missing/Module[.]pm}sx,                         'and gives the reason of perl' );
};

subtest 'a language nobody has says so, and says what there is' => sub {
    my $error = exception { Configd->language('nosuchthing') };
    like( $error, qr/No[ ]language[ ]'nosuchthing'/sx, 'names what was asked for' );
    like( $error, qr/postfix/sx,                       'and what it could have been' );

    # It becomes part of a module name.
    like( exception { Configd->language('../../etc/passwd') }, qr/is[ ]not[ ]a[ ]language[ ]name/sx, 'and a path is not a name' );

    my @known = Configd->languages();
    ok( scalar( grep { $_ eq 'postfix' } @known ), 'postfix is one of the languages found on disk' );
};

done_testing();
