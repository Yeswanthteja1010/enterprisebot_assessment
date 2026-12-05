# -------------------------
# Stage 1: Builder
# -------------------------
FROM python:3.12.6-slim-bookworm AS builder

WORKDIR /build

COPY requirements.txt .

RUN pip install --no-cache-dir --upgrade pip \
    && pip wheel --no-cache-dir --wheel-dir /wheels -r requirements.txt


# -------------------------
# Stage 2: Runtime
# -------------------------
FROM python:3.12.6-slim-bookworm AS runtime

WORKDIR /app

# Create a dedicated non-root user
RUN useradd --create-home --shell /usr/sbin/nologin appuser

# Install Python dependencies built in the builder stage
COPY --from=builder /wheels /wheels

RUN pip install --no-cache-dir --no-index --find-links=/wheels /wheels/* \
    && rm -rf /wheels

# Copy application source
COPY app.py .

# Run the application as non-root
USER appuser

EXPOSE 8080

CMD ["python", "app.py"]