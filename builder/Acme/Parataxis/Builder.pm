# Based on Module::Build::Tiny which is copyright (c) 2011 by Leon Timmermans, David Golden.
# Module::Build::Tiny is free software; you can redistribute it and/or modify it under
# the same terms as the Perl 5 programming language system itself.
use v5.40;
use feature 'class';
no warnings 'experimental::class';
#
class    #
    Acme::Parataxis::Builder {
    use Config;
    use CPAN::Meta;
    use ExtUtils::Config;
    use ExtUtils::Install qw[pm_to_blib install];
    use ExtUtils::InstallPaths 0.002;
    use ExtUtils::Helpers 0.028 qw[make_executable split_like_shell detildefy];
    use File::Basename          qw[basename dirname];
    use File::Copy              qw[copy];
    use File::Path              qw[mkpath rmtree];
    use File::Spec::Functions   qw[catfile catdir rel2abs abs2rel];
    use Getopt::Long            qw[GetOptionsFromArray];
    use JSON::PP 2              qw[encode_json decode_json];
    use Path::Tiny              qw[path];
    #
    field $action        : param //= 'build';
    field $meta          : reader = CPAN::Meta->load_file('META.json');
    field $install_base  : param //= '';
    field $installdirs   : param //= '';
    field $install_path  : param //= {};
    field $config        : param //= {};
    field $uninst        : param //= 0;
    field $verbose       : param //= 0;
    field $dry_run       : param //= 0;
    field $pureperl      : param //= 0;
    field $jobs          : param //= 1;
    field $destdir       : param //= '';
    field $prefix        : param //= '';
    field $install_paths : reader;
    #
    ADJUST {
        -e 'META.json' or die "No META information provided\n";
    }
    #
    method write_file ( $filename, $content ) { path($filename)->spew_raw($content) or die "Could not open $filename: $!\n" }
    method read_file  ($filename)             { path($filename)->slurp_utf8         or die "Could not open $filename: $!\n" }

    method _init_install_paths () {
        $_ = detildefy($_) for grep {defined} $install_base, $destdir, $prefix, values %$install_path;
        my $eu_config = ExtUtils::Config->new($config);
        $install_paths = ExtUtils::InstallPaths->new(
            dist_name    => $meta->name,
            config       => $eu_config,
            install_base => $install_base,
            installdirs  => $installdirs,
            install_path => $install_path,
            destdir      => $destdir,
            prefix       => $prefix
        );
    }

    method _needs_build ( $target, @sources ) {
        return 1 unless -e $target;
        my $tm = ( stat $target )[9];
        for my $src (@sources) {
            return 1 if -e $src && ( stat $src )[9] > $tm;
        }
        return 0;
    }

    method step_build () {
        for my $pl_file ( find( qr/\.PL$/, 'lib' ) ) {
            ( my $pm = $pl_file ) =~ s/\.PL$//;
            if ( $self->_needs_build( $pm, $pl_file ) ) {
                system $^X, $pl_file->stringify, $pm and die "$pl_file returned $?\n";
            }
        }
        require Affix::Build;
        my $arch_dir = catdir(qw[blib arch auto Acme Parataxis]);
        my $temp_dir = catdir(qw[temp parataxis]);
        mkpath( $arch_dir, $verbose );
        mkpath( $temp_dir, $verbose );
        my $lib_name = ( $^O eq 'MSWin32' ? '' : 'lib' ) . 'parataxis.' . $Config{so};
        my $dest_lib = catfile( $arch_dir, $lib_name );

        if ( $self->_needs_build( $dest_lib, 'lib/Acme/Parataxis.c' ) ) {
            say 'Building libparataxis...';
            my $is_msvc      = ( $^O eq 'MSWin32' && $Config{cc} =~ /\bcl(?:\.exe)?\b/i );
            my @extra_cflags = $is_msvc ? ('/std:c11') : ( '-std=c11', '-fno-lto', ( $^O eq 'openbsd' ? '-fno-ret-protector' : () ) );
            my @extra_ldflags;
            if ( $^O eq 'MSWin32' ) {
                my $core     = File::Spec->catdir( $Config{archlibexp}, 'CORE' );
                my $perl_lib = $Config{libperl} =~ s/^lib//r =~ s/\.(?:a|lib)$//r;
                if ($is_msvc) {
                    push @extra_ldflags, "/LIBPATH:$core", "$perl_lib.lib", 'ws2_32.lib';
                }
                else {
                    push @extra_ldflags, "-L$core", "-l$perl_lib", '-lws2_32';
                }
            }
            elsif ( $^O eq 'darwin' ) {
                push @extra_ldflags, '-undefined dynamic_lookup';
            }
            else {
                push @extra_ldflags, '-Wl,-z,nobtcfi' if $^O eq 'openbsd';
                if ( $Config{useshrplib} && $Config{useshrplib} ne 'false' ) {
                    my $core = File::Spec->catdir( $Config{archlibexp}, 'CORE' );
                    push @extra_ldflags, "-L$core", "-Wl,-rpath,$core";
                    push @extra_ldflags, grep {length} split ' ', ( $Config{ldflags} // '' ) if $^O eq 'android';
                    push @extra_ldflags, '-lperl'
                        if grep { -e File::Spec->catfile( $core, $_ ) } qw[libperl.so libperl.a libperl.dylib libperl.dll.a];
                }
            }
            push @extra_cflags,  grep {length} split ' ', ( $ENV{PARATAXIS_EXTRA_CFLAGS}  // '' );
            push @extra_ldflags, grep {length} split ' ', ( $ENV{PARATAXIS_EXTRA_LDFLAGS} // '' );
            my $core_inc = File::Spec->catdir( $Config{archlibexp}, 'CORE' );
            my @inc      = map { ( $is_msvc ? '/I' : '-I' ) . $_ } ( $core_inc, 'src' );
            my $build    = Affix::Build->new(
                name      => 'parataxis',
                build_dir => $temp_dir,
                clean     => 0,
                flags     => { cflags => join( ' ', $Config{ccflags}, @extra_cflags, @inc ), ldflags => join( ' ', @extra_ldflags ) }
            );
            $build->add('lib/Acme/Parataxis.c');
            say 'Compiling and linking...';
            my $built_lib = $build->compile_and_link() || catfile( $temp_dir, $lib_name );
            copy( $built_lib, $dest_lib ) or die "Failed to copy $built_lib to $dest_lib: $!\n";
            chmod 0755, $dest_lib or die "Failed to chmod $dest_lib: $!\n";
            say 'Build complete.';
        }
        my %modules = map { $_ => catfile( 'blib', $_ ) } find( qr/\.pm$/,  'lib' );
        my %docs    = map { $_ => catfile( 'blib', $_ ) } find( qr/\.pod$/, 'lib' );
        my %scripts = map { $_ => catfile( 'blib', $_ ) } find( qr/(?:)/,   'script' );
        my %sdocs   = map { $_ => delete $scripts{$_} } grep {/\.pod$/} keys %scripts;
        pm_to_blib( { %modules, %docs, %sdocs }, catdir(qw[blib lib auto]) );
        if (%scripts) {
            mkpath( catdir(qw[blib script]), $verbose );
            for my $src ( keys %scripts ) {
                my $dest    = $scripts{$src};
                my $content = path($src)->slurp_raw;
                $content =~ s{^#!.*perl.*}{#!$^X};
                path($dest)->spew_raw($content);
                make_executable($dest);
            }
        }
        my %dist_shared   = map { $_ => catfile( qw[blib lib auto share dist],   $meta->name, abs2rel( $_, 'share' ) ) } find( qr/(?:)/, 'share' );
        my %module_shared = map { $_ => catfile( qw[blib lib auto share module], abs2rel( $_, 'module-share' ) ) } find( qr/(?:)/, 'module-share' );
        pm_to_blib( { %dist_shared, %module_shared }, catdir(qw[blib lib auto]) ) if %dist_shared || %module_shared;
        mkpath( catdir(qw[blib arch]), $verbose );
        return 0;
    }
    method step_clean ()     { rmtree( $_, $verbose ) for qw[blib temp];                                            return 0 }
    method step_realclean () { rmtree( $_, $verbose ) for qw[blib temp Build _build_params MYMETA.yml MYMETA.json]; return 0 }

    method step_install () {
        $self->step_build();
        $self->_init_install_paths();
        install(
            [   from_to           => $install_paths->install_map,
                verbose           => $verbose,
                dry_run           => $dry_run,
                uninstall_shadows => $uninst,
                skip              => undef,
                always_copy       => 1
            ]
        );
        return 0;
    }

    method step_test () {
        $self->step_build();
        require TAP::Harness::Env;
        my @libs = map { rel2abs( catdir( 'blib', $_ ) ) } qw[arch lib];
        local $ENV{PERL5LIB} = join( $Config{path_sep}, @libs, ( defined $ENV{PERL5LIB} ? $ENV{PERL5LIB} : () ) );
        my %test_args = ( verbosity => $verbose, jobs => $jobs, color => -t STDOUT, lib => \@libs );
        my $agg       = TAP::Harness::Env->create( \%test_args )->runtests( sort map { $_->stringify } find( qr/\.t$/, 't' ) );
        return $agg->has_errors ? 1 : 0;
    }

    method Build (@args) {
        my $method = $self->can( 'step_' . $action ) // die "No such action '$action'\n";
        exit $method->($self);
    }

    sub _parse_argv (@sources) {
        my %opts;
        my @remaining;
        for my $src (@sources) {
            my @copy = @$src;
            Getopt::Long::Configure(qw[pass_through no_auto_abbrev]);
            GetOptionsFromArray( \@copy, \%opts,
                qw[install_base=s install_path=s% installdirs=s destdir=s prefix=s config=s% uninst:1 verbose:1 dry_run:1 pureperl:1 pureperl_only:1 jobs=i]
            );
            push @remaining, @copy;
        }
        $opts{pureperl} = delete $opts{pureperl_only} if exists $opts{pureperl_only};
        $opts{action}   = shift @remaining            if @remaining && $remaining[0] =~ /\A\w+\z/;
        return %opts;
    }

    method Build_PL () {
        say sprintf 'Creating new Build script for %s %s', $meta->name, $meta->version;
        $self->write_file( 'Build', sprintf <<~'EOF', $^X, __PACKAGE__, __PACKAGE__, __PACKAGE__ );
            #!%s
            use lib 'builder';
            use %s;
            use JSON::PP qw[decode_json];
            use Path::Tiny qw[path];
            my $params = -e '_build_params' ? decode_json( path('_build_params')->slurp_raw ) : [ [], [] ];
            my %%opts = %s::_parse_argv( @$params, \@ARGV );
            %s->new(%%opts)->Build();
            EOF
        make_executable('Build');
        my @env = defined $ENV{PERL_MB_OPT} ? split_like_shell( $ENV{PERL_MB_OPT} ) : ();
        $self->write_file( '_build_params', encode_json( [ \@env, \@ARGV ] ) );
        if ( my $dynamic = $meta->custom('x_dynamic_prereqs') ) {
            my %meta = ( %{ $meta->as_struct }, dynamic_config => 0 );
            my %opts = _parse_argv( \@env, \@ARGV );
            $self->$_( $opts{$_} ) for ();    # keep $self clean; parse paths via helper
            require CPAN::Requirements::Dynamic;
            my $dynamic_parser = CPAN::Requirements::Dynamic->new();
            my $prereq         = $dynamic_parser->evaluate($dynamic);
            $meta{prereqs} = $meta->effective_prereqs->with_merged_prereqs($prereq)->as_string_hash;
            $meta = CPAN::Meta->new( \%meta );
        }
        $meta->save('MYMETA.json');
    }

    sub find ( $pattern, $base ) {
        return () unless -d $base;
        $base = path($base) unless builtin::blessed $base;
        my $found = $base->visit(
            sub ( $path, $state ) {
                $state->{$path} = $path if -f $path && $path =~ $pattern;
            },
            { recurse => 1 }
        );
        return values %$found;
    }
    };
#
1;
