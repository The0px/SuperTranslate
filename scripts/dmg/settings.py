# Disposition du .dmg pour dmgbuild : fond, taille de la fenêtre et place des deux icônes.
#   dmgbuild -s scripts/dmg/settings.py -D app=chemin/SuperTranslate.app SuperTranslate sortie.dmg
import os.path

app = defines["app"]
here = os.path.dirname(os.path.abspath(__file__)) if "__file__" in globals() else "scripts/dmg"

format = "UDZO"
files = [app]
symlinks = {"Applications": "/Applications"}
badge_icon = os.path.join(app, "Contents/Resources/AppIcon.icns")

background = os.path.join(here, "background.tiff")
window_rect = ((200, 160), (660, 400))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
icon_size = 128
text_size = 13
# Centres des icônes, de part et d'autre de la flèche du fond.
icon_locations = {"SuperTranslate.app": (180, 170), "Applications": (480, 170)}
hide_extension = ["SuperTranslate.app"]
