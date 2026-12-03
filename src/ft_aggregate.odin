package main

ft_aggregate_unscored :: proc(pipeline: ^FT_Pipeline, knn: bool) -> bool {
	return !knn && !pipeline.add_scores && !labels_on && !search_order_whole()
}
