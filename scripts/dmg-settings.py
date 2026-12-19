# dmgbuild settings for esoji's installer window: the app on the left, Applications on the right, an arrow between
# them on the background (design/dmg/make-background.swift draws it; dmgbuild adds background@2x.png for Retina).
# Used by release.sh:  dmgbuild -s scripts/dmg-settings.py -D app=<path to esoji.app> -D root=<repo> esoji <out.dmg>
import os.path

application = defines["app"]  # noqa: F821  (dmgbuild provides `defines`)
root = defines["root"]  # noqa: F821
appname = os.path.basename(application)

format = "UDZO"
filesystem = "HFS+"
files = [application]
symlinks = {"Applications": "/Applications"}
icon = os.path.join(root, "design", "Esoji.icns")  # the mounted volume's icon

background = os.path.join(root, "design", "dmg", "background.png")
window_rect = ((200, 140), (660, 400))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
icon_size = 128
text_size = 13
icon_locations = {appname: (165, 200), "Applications": (495, 200)}
hide_extensions = [appname]
