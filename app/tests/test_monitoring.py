def test_metrics_endpoint_exposes_prometheus_metrics(client):
    client.get("/health")

    response = client.get("/metrics")

    assert response.status_code == 200
    assert response.headers["content-type"].startswith("text/plain")
    assert "http_requests_total" in response.text
    assert 'handler="/health"' in response.text
    assert "http_request_duration_seconds" in response.text
