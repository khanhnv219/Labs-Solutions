FROM python:3.13-slim

ENV PYTHONUNBUFFERED=1
EXPOSE 8080
WORKDIR /app

COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

COPY chef.py ./

# Shell form so Cloud Run $PORT is honoured (defaults to 8080).
# CORS/XSRF off: Cloud Run / Web Preview proxy origins otherwise get
# "Rejecting WebSocket connection with disallowed Origin or Host header".
ENTRYPOINT ["sh", "-c", "exec streamlit run chef.py --server.port=${PORT:-8080} --server.address=0.0.0.0 --server.headless=true --server.enableCORS=false --server.enableXsrfProtection=false --browser.gatherUsageStats=false"]
