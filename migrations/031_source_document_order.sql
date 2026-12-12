CREATE INDEX idx_source_documents_recent ON source_documents(retrieved_at DESC, id DESC);
CREATE INDEX idx_source_documents_source_recent ON source_documents(source_id, retrieved_at DESC, id DESC);
