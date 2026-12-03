import subprocess
import sys
from pathlib import Path

import pytest

FIXTURE = Path(__file__).parent / "fixtures" / "meeting.wav"


@pytest.fixture(scope="session")
def fixture_wav() -> Path:
    if not FIXTURE.exists():
        subprocess.run([sys.executable, str(FIXTURE.parent / "make_fixture.py")], check=True)
    return FIXTURE
