"""Apply the release privacy policy before a new engine enters live testing."""
from pathlib import Path
import sys

import publish


if __name__ == "__main__":
    stage = Path(sys.argv[1])
    if not stage.is_dir() or stage.is_symlink() or not any(stage.iterdir()):
        sys.exit("Missing staged engine payload")
    publish.check_privacy(stage, exported=False)
