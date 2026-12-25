import os
import sys

CURRENT_PREFIX_VERSION = "11.0-200"


def file_exists(path, *, follow_symlinks):
    return os.path.exists(path) if follow_symlinks else os.path.lexists(path)


class CompatData:
    def __init__(self, base_dir):
        self.prefix_dir = os.path.join(base_dir, "pfx/")

    def upgrade_pfx(self, old_ver):
        print("prefix of", old_ver)

    def setup_prefix(self, old_ver):
        if old_ver:
            self.upgrade_pfx(old_ver)


CompatData(sys.argv[1]).setup_prefix(sys.argv[2])
