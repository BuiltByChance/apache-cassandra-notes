TRACING ON;
SELECT state FROM review_storage.order_state WHERE id = 'O-101';
SELECT state FROM review_storage.order_state WHERE id = 'O-missing';
TRACING OFF;
