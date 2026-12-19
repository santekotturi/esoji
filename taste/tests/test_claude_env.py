"""claude gets only its login and the way to Anthropic, never the other tokens a shell may have handed the app."""
from taste.cloud import claude_env


def test_claude_env_keeps_only_what_claude_needs():
    env = {"HOME": "/Users/x", "PATH": "/bin", "LANG": "en_US.UTF-8", "LC_ALL": "C", "ANTHROPIC_API_KEY": "k",
           "CLAUDE_CONFIG_DIR": "/c", "HTTPS_PROXY": "http://p",
           "SSH_AUTH_SOCK": "/s", "APIFY_TOKEN": "t", "GITHUB_TOKEN": "g", "AWS_SECRET_ACCESS_KEY": "a",
           "CLAUDE_CODE_MESSAGING_TOKEN": "m", "ESOJI_LIBRARY_HINT": "h"}
    out = claude_env(env)
    assert set(out) == {"HOME", "PATH", "LANG", "LC_ALL", "ANTHROPIC_API_KEY", "CLAUDE_CONFIG_DIR", "HTTPS_PROXY"}
