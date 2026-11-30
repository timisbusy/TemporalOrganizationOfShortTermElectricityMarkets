# Shared definitions of the cluster experiments, for the post-analysis modules that compare results across the eight
# clusters (PostAnalysisClusterDesignComparison, PostAnalysisClusterBalancingDispatch, PostAnalysisClusterAgentSurplus,
# PostAnalysisClusterWindowLength):
#   - CLUSTER_RANGES: the date range in each cluster's run names (Cluster<n>_<design>_<range>[_high_storage])
#   - STORAGE_VARIANTS: storage variant label => run-name suffix
#   - SEASON_GROUPS / DEFAULT_TIME_RANGE: how clusters are grouped in the plots, and the analysed MTUs
#   - LatestResultsDir / ClusterRunDir: find the latest results directory of a cluster run
#   - SeasonLayout / AnnotateSeasons: x positions of clusters grouped by season, and the season labels, for the
#     grouped-bar figures
# Like post_analysis_common.jl, each module that needs it includes its own copy (include("./post_analysis_cluster_common.jl")).

module PostAnalysisClusterCommon

using Plots

const CLUSTER_RANGES = [
	"20240726_20240731", "20240919_20240924", "20241104_20241109", "20250304_20250309",
	"20250506_20250511", "20251031_20251105", "20251103_20251108", "20251106_20251111",
]
const STORAGE_VARIANTS = ["small" => "", "large" => "_high_storage"] # label => suffix of the run name (the existing runs keep their _high_storage names)
const SEASON_GROUPS = ["Winter" => [3, 6, 7, 8], "Spring/Summer" => [1, 2, 4, 5]]
const DEFAULT_TIME_RANGE = 24:167 # the 6 analysed days of the cluster experiments (1 day spin-up)

# the latest results/{timestamp}_{experiment_name} directory
function LatestResultsDir(experiment_name; results_dir = "results")
	pattern = Regex("^\\d+_" * experiment_name * "\$")
	candidates = sort(filter(d -> occursin(pattern, d), readdir(results_dir)); by = d -> parse(Int, first(split(d, "_"))))
	isempty(candidates) && throw("no results directory for experiment $experiment_name under $results_dir")
	return joinpath(results_dir, last(candidates))
end

# the latest results directory of one cluster run, e.g. ClusterRunDir(3, "rolling_36", "_high_storage")
ClusterRunDir(cluster, design, suffix; results_dir = "results") =
	LatestResultsDir("Cluster$(cluster)_$(design)_$(CLUSTER_RANGES[cluster])$suffix"; results_dir = results_dir)

# x layout of the given clusters, grouped by season with a one-slot gap between groups (empty groups dropped):
# positions (cluster => x), ordered (clusters in plotting order), groups ((label, clusters) per season),
# group_centres (x of each group's label) and xlims
function SeasonLayout(clusters)
	groups = filter(g -> !isempty(g[2]), [(label, filter(in(clusters), members)) for (label, members) in SEASON_GROUPS])
	positions = Dict{Int,Float64}()
	slot = 0.0
	group_centres = Float64[]
	for (_, members) in groups
		first_slot = slot + 1
		for c in members
			slot += 1
			positions[c] = slot
		end
		push!(group_centres, (first_slot + slot) / 2)
		slot += 1 # gap between the groups
	end
	ordered = [c for (_, members) in groups for c in members]
	return (positions = positions, ordered = ordered, groups = groups, group_centres = group_centres, xlims = (0.4, slot - 0.4))
end

# season labels along the bottom of a grouped-bar figure (ymin, span: its y range, see the callers' y limits)
function AnnotateSeasons!(p, layout, ymin, span)
	for ((label, _), centre) in zip(layout.groups, layout.group_centres)
		Plots.annotate!(p, centre, ymin + 0.035 * span, Plots.text(label, 11, :bold))
	end
	return p
end

end;
