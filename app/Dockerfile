FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# アプリは root ではない専用ユーザーで動かす
RUN useradd --system --uid 10001 --no-create-home --shell /usr/sbin/nologin labapp
COPY main.py .

USER 10001
EXPOSE 8000
CMD ["python3", "main.py"]
