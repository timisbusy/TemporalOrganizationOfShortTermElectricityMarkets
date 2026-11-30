# Two market designs compared across the experiment clusters: the % change of socioeconomic welfare, production costs
# and demand utility of a subject design vs a base design ((subject - base) / |base|), one bar per KPI per cluster,
# with the clusters grouped by season (PostAnalysisClusterCommon.SEASON_GROUPS: winter 3,6,7,8; Spring/Summer 1,2,4,5).
# The default pair is fixed_36 (base) vs rolling_36 (subject); PostAnalysisClusterWindowLength uses it for
# rolling_36 vs rolling_72.
# One figure per storage variant (regular, high) and per KPI view:
#   - "energy": the energy-only KPIs (final_dispatch_decisions_energy.xlsx), the default KPI export;
#   - "total":  the KPIs of the total (delivered) dispatch, energy + balancing.
# The two views can differ noticeably (the energy-only plan is not a physical dispatch for storage - see
# the balancing/energy split notes), so both are written. Positive bars mean the subject design is higher; note that a
# higher production cost is a worse outcome, unlike SEW and demand utility.
#
# Results are looked up as the latest results/{timestamp}_{Cluster<n>_{design}_{range}[_high_storage]} directory of each
# experiment (override with `results_dir`). Writes into {output_base}/cluster_<comparison>/ - cluster_fixed_vs_rolling/
# for the default pair - the PNGs and cluster_<comparison>.xlsx (the % changes and the euro differences, one sheet per
# view and storage variant).

module PostAnalysisClusterDesignComparison

using DataFrames, XLSX, Plots

include("../post_analysis_common.jl")
include("./post_analysis_cluster_common.jl")

const CC = PostAnalysisClusterCommon
const VIEWS = ["energy", "total"]
const KPIS = [
	("Socioeconomic Welfare", Symbol("Socioeconomic Welfare (€)")),
	("Production Costs", Symbol("Production Costs (€)")),
	("Demand Utility", Symbol("Demand Utility (€)")),
]
const DEFAULT_BASE, DEFAULT_SUBJECT = "fixed_36", "rolling_36"

# "rolling_72" -> "Rolling 72h"
DesignLabel(design) = join(titlecase.(split(design, "_")), " ") * "h"

# file/folder name of a comparison: "fixed_vs_rolling" for the default pair (the existing output names), otherwise
# "<base>_vs_<subject>"
ComparisonName(base_design, subject_design) =
	(base_design, subject_design) == (DEFAULT_BASE, DEFAULT_SUBJECT) ? "fixed_vs_rolling" : "$(base_design)_vs_$(subject_design)"

# KPI => (subject - base in EUR, % change vs base) for one cluster, storage suffix and view
function Differences(cluster, suffix, view; time_range = CC.DEFAULT_TIME_RANGE, results_dir = "results", base_design = DEFAULT_BASE, subject_design = DEFAULT_SUBJECT)
	case_paths = Dict(
		"Base" => CC.ClusterRunDir(cluster, base_design, suffix; results_dir = results_dir),
		"Subject" => CC.ClusterRunDir(cluster, subject_design, suffix; results_dir = results_dir),
	)
	indicators(case) = view == "energy" ?
		PostAnalysisCommon.CalculateCaseEnergyIndicators(case_paths, case; time_range = time_range).economic_indicators :
		PostAnalysisCommon.CalculateCaseIndicators(case_paths, case; time_range = time_range).economic_indicators
	base, subject = indicators("Base"), indicators("Subject")
	result = Dict{String,Tuple{Float64,Float64}}()
	for (name, symbol) in KPIS
		b, s = Float64(base[1, symbol]), Float64(subject[1, symbol])
		result[name] = (s - b, b == 0 ? NaN : 100 * (s - b) / abs(b))
	end
	return result
end

# diffs_by_cluster: cluster => Differences result
function PlotDifferences(diffs_by_cluster, storage, view, analysis_dir_path; comparison = "$(DesignLabel(DEFAULT_SUBJECT)) vs $(DesignLabel(DEFAULT_BASE))",
		file_prefix = ComparisonName(DEFAULT_BASE, DEFAULT_SUBJECT))
	width = 0.25 # one bar per KPI, centred on the cluster's tick
	layout = CC.SeasonLayout(collect(keys(diffs_by_cluster)))
	ordered = layout.ordered
	all_values = [diffs_by_cluster[c][name][2] for c in ordered for (name, _) in KPIS]
	span = maximum(all_values) - minimum(all_values) + 1
	margin = 0.08 * span
	ymin, ymax = min(0.0, minimum(all_values)) - margin - 0.07 * span, max(0.0, maximum(all_values)) + margin
	p = Plots.plot(ylabel = "$comparison (% Change)",
		title = "$comparison, $(titlecase(storage)) Storage ($(view == "energy" ? "Energy-Only" : "Total Delivered") KPIs)",
		xticks = (getindex.(Ref(layout.positions), ordered), ["C$c" for c in ordered]), xlims = layout.xlims,
		ylims = (ymin, ymax), legend = :outertopright, size = (1100, 550),
		left_margin = 10Plots.mm, bottom_margin = 8Plots.mm)
	for (k, (name, _)) in enumerate(KPIS)
		Plots.bar!(p, [layout.positions[c] + (k - (length(KPIS) + 1) / 2) * width for c in ordered],
			[diffs_by_cluster[c][name][2] for c in ordered]; bar_width = width, label = name)
	end
	Plots.hline!(p, [0.0]; color = :black, label = "")
	CC.AnnotateSeasons!(p, layout, ymin, span)
	savefig(p, joinpath(analysis_dir_path, "$(file_prefix)_$(storage)_$(view).png"))
	return p
end

# Cluster, then per KPI its % change and its euro difference
function DifferencesTable(diffs, clusters)
	table = DataFrame(Cluster = ["Cluster$c" for c in clusters])
	for (name, _) in KPIS
		table[!, "$name (% change)"] = [d[name][2] for d in diffs]
	end
	for (name, _) in KPIS
		table[!, "$name (€ difference)"] = [d[name][1] for d in diffs]
	end
	return table
end

function PerformAnalysis(; clusters = 1:length(CC.CLUSTER_RANGES), time_range = CC.DEFAULT_TIME_RANGE, results_dir = "results",
		base_design = DEFAULT_BASE, subject_design = DEFAULT_SUBJECT,
		output_base = PostAnalysisCommon.NewAnalysisOutputDir(Dict("results_dir" => results_dir); label = "cluster_" * ComparisonName(base_design, subject_design)))
	name = ComparisonName(base_design, subject_design)
	comparison = "$(DesignLabel(subject_design)) vs $(DesignLabel(base_design))"
	analysis_dir_path = joinpath(output_base, "cluster_$name")
	mkpath(analysis_dir_path)
	sheets = Pair{String,DataFrame}[]
	for view in VIEWS, (storage, suffix) in CC.STORAGE_VARIANTS
		diffs = [Differences(c, suffix, view; time_range = time_range, results_dir = results_dir, base_design = base_design, subject_design = subject_design) for c in clusters]
		display(PlotDifferences(Dict(zip(clusters, diffs)), storage, view, analysis_dir_path; comparison = comparison, file_prefix = name))
		push!(sheets, "$view $storage" => DifferencesTable(diffs, clusters))
	end
	XLSX.writetable(joinpath(analysis_dir_path, "cluster_$name.xlsx"), sheets...)
	println("cluster $comparison plots written to $analysis_dir_path")
	return output_base
end

end;
