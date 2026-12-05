import os
import socket
from pathlib import Path

from flask import Flask, jsonify

app = Flask(__name__)


def setting(name, default="unknown"):
    # In Kubernetes the ConfigMap is also mounted at CONFIG_DIR; mounted files are
    # refreshed by the kubelet when the ConfigMap changes, env vars are not.
    config_dir = os.getenv("CONFIG_DIR")
    if config_dir:
        path = Path(config_dir) / name
        if path.is_file():
            return path.read_text().strip()
    return os.getenv(name, default)


@app.get("/")
def index():
    return jsonify(
        {
            "app": setting("APP_NAME"),
            "version": setting("VERSION"),
            "pod": socket.gethostname(),
        }
    )


@app.get("/healthz")
def healthz():
    return jsonify({"status": "ok"}), 200


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=int(os.getenv("PORT", "8080")))
