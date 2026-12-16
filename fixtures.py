"""Offline tests always use the tracked example, even on a configured Mac."""
from pathlib import Path

from policy import parse

SOURCE = Path(__file__).with_name("rules.yaml").read_text()


def example():
    return parse(SOURCE)
