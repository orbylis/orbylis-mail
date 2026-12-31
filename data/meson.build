icon_sizes = ['16', '24', '32', '48', '64', '128']

foreach i : icon_sizes
    install_data(
        join_paths('icons', i + '.svg'),
        install_dir: get_option('datadir') / 'icons' / 'hicolor' / i + 'x' + i / 'apps',
        rename: meson.project_name() + '.svg'
    )
    install_data(
        join_paths('icons', i + '.svg'),
        install_dir: get_option('datadir') / 'icons' / 'hicolor' / i + 'x' + i + '@2' / 'apps',
        rename: meson.project_name() + '.svg'
    )
endforeach

install_data(
    meson.project_name() + '.gschema.xml',
    'io.elementary.mail.gschema.xml',
    install_dir: get_option('datadir') / 'glib-2.0' / 'schemas'
)

install_data(
    meson.project_name() + '.apparmor',
    install_dir: get_option('sysconfdir') / 'apparmor.d',
    rename: meson.project_name()
)

i18n.merge_file (
    input: meson.project_name() + '.desktop.in',
    output: meson.project_name() + '.desktop',
    install: true,
    install_dir: get_option('datadir') / 'applications',
    po_dir: meson.project_source_root() / 'po' / 'extra',
    type: 'desktop'
)

i18n.merge_file (
    input: 'mail.metainfo.xml.in',
    output: meson.project_name() + '.metainfo.xml',
    install: true,
    install_dir: get_option('datadir') / 'metainfo',
    po_dir: meson.project_source_root () / 'po' / 'extra'
)

# Lets D-Bus start Mail without a window when Orby asks about mail
service = configuration_data()
service.set('bindir', get_option('prefix') / get_option('bindir'))
configure_file(input: 'org.orbylis.mail.service.in', output: 'org.orbylis.mail.service', configuration: service,
               install_dir: get_option('datadir') / 'dbus-1' / 'services')
