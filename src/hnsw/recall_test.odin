package hnsw

RECALL_POINTS :: 10_000
RECALL_QUERIES :: 200
RECALL_K :: 10
RECALL_EF :: 100
RECALL_EF_WIDE :: 400

Unit_Recall :: struct {
	fresh:      f64,
	stored:     f64,
	fresh_wide: f64,
}
