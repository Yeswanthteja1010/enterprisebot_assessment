import os
import socket

from flask import Flask, jsonify

app = Flask(__name__)

APP_NAME = os.getenv("APP_NAME", "demo1")
VERSION = os.getenv("VERSION", "1.0.0")


@app.get("/")
def index():
    return jsonify(
        {
            "app": APP_NAME,
            "version": VERSION,
            "pod": socket.gethostname(),
        }
    )


@app.get("/healthz")
def healthz():
    return jsonify({"status": "ok"}), 200


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080)   