# Summary workbook and box plots of ClusterErrorSweep (src/lib/experiments/cluster_error_sweep.jl): fixed 36 vs rolling
# 36 across many wind forecast error realizations, per experiment cluster and storage size.
#
# Reads results/sweep_{name}/cluster{c}_{storage}/kpis.csv and writes into results/sweep_{name}/summary/:
#   cluster_error_sweep.xlsx   one row per cluster, storage size and KPI: fixed and rolling across seeds, and the paired
#                              rolling - fixed difference (sheets: welfare and curtailment, prices, trade shares, net trades)
#   *.png                      box plots across seeds
# Rerunnable on a sweep still in progress (the files are read from copies).
#
#   julia --project=. -e 'include("src/lib/post_analysis/analyses/post_analysis_cluster_error_sweep.jl"); PostAnalysisClusterErrorSweep.PerformAnalysis()'

module PostAnalysisClusterErrorSweep

using CSV, DataFrames, XLSX, Plots, StatsPlots, Statistics

include("./post_analysis_error_realization_sweep.jl")
const E = PostAnalysisErrorRealizationSweep

const STORAGES = ["small", "large"]
const TRADERS = ["peak" => "Peak", "demand_high" => "Demand, high bid", "demand_moderate" => "Demand, moderate bid",
    "demand" => "Demand, combined", "storage" => "Storage"]
const SEGMENTS = ["decrease" => "wind-decrease MTUs", "increase" => "wind-increase MTUs"]

# column => label, per sheet
const SEW = ["sew" => "SEW, energy segment (€)", "combined_sew" => "SEW, energy and balancing combined (€)"]
const STORAGE_LEVELS = ["start_soc" => "Storage entering the analysed period (MWh)", "end_soc" => "Storage at the end of the period (MWh)"]
const CURTAILMENT = ["wind_spillage" => "Wind curtailment (MWh)", "solar_spillage" => "Solar curtailment (MWh)"]
const WELFARE = [SEW; STORAGE_LEVELS; CURTAILMENT]
const PRICES = ["price_mean" => "Mean volume-weighted energy price (€/MWh)", "price_std" => "Standard deviation of the price across MTUs (€/MWh)"]
const SHARES = ["$(t)_share_$(s)_pct" => "$tl: share of trades in $sl (%)" for (s, sl) in SEGMENTS for (t, tl) in TRADERS]
const NETS = vcat(["$(t)_net_$(s)_mwh" => "$tl: net traded in $sl (MWh)" for (s, sl) in SEGMENTS for (t, tl) in TRADERS],
    ["total_net_$(s)_mwh" => "All agents: net traded in $sl (MWh)" for (s, sl) in SEGMENTS],
    ["wind_$(s)_change_mwh" => "Wind forecast change in $sl (MWh)" for (s, sl) in SEGMENTS],
    ["wind_$(s)_mtus" => "Number of $sl" for (s, sl) in SEGMENTS])

function Load(sweep_dir)
    frames = DataFrame[]
    for dir in readdir(sweep_dir; join=true)
        path = joinpath(dir, "kpis.csv")
        isfile(path) && push!(frames, CSV.read(IOBuffer(read(path)), DataFrame))
    end
    isempty(frames) && error("no kpis.csv under $sweep_dir")
    return vcat(frames...)
end

# the two designs of one cluster and storage size, row-aligned by seed
function Paired(df, cluster, storage)
    rows(design) = sort(df[(df.cluster.==cluster).&(df.storage.==storage).&(df.design.==design), :], :seed)
    fixed, rolling = rows("fixed"), rows("rolling")
    fixed.seed == rolling.seed || error("cluster $cluster $storage: fixed and rolling cover different seeds")
    return fixed, rolling
end

Cases(df) = [(c, s) for c in sort(unique(df.cluster)) for s in STORAGES if any((df.cluster .== c) .& (df.storage .== s))]

function Table(df, kpis; pooled=false)
    rows = NamedTuple[]
    for (column, label) in kpis, (cluster, storage) in Cases(df)
        fixed, rolling = Paired(df, cluster, storage)
        f, r = Float64.(fixed[!, column]), Float64.(rolling[!, column])
        d = r .- f
        row = (; Symbol("KPI") => label, :Cluster => cluster, :Storage => storage, :Seeds => length(d),
            Symbol("Fixed mean") => mean(f), Symbol("Fixed std") => std(f), Symbol("Fixed median") => median(f),
            Symbol("Rolling mean") => mean(r), Symbol("Rolling std") => std(r), Symbol("Rolling median") => median(r),
            Symbol("Rolling - fixed mean") => mean(d), Symbol("Rolling - fixed std error") => E.standard_error(d),
            Symbol("Rolling - fixed P5") => quantile(d, 0.05), Symbol("Rolling - fixed P95") => quantile(d, 0.95),
            Symbol("Seeds rolling > fixed") => count(>(1e-6), d), Symbol("Seeds rolling < fixed") => count(<(-1e-6), d))
        if pooled
            # share of the summed net trades over all seeds: not swung by seeds with a small total
            net = replace(replace(column, "_share_" => "_net_"), "_pct" => "_mwh")
            total = replace(net, r"^.*_net_" => "total_net_")
            share(x) = 100 * sum(x[!, net]) / sum(x[!, total])
            row = merge(row, (; Symbol("Fixed pooled share") => share(fixed), Symbol("Rolling pooled share") => share(rolling)))
        end
        push!(rows, row)
    end
    return DataFrame(rows)
end

function Interpretation()
    rows = [
        "Scenarios" => "Each seed is one wind forecast error realization (the experiments' own generator at their noiseLevel). The same seed is used for fixed 36 and rolling 36, so differences are paired. Demand is not locked in the balancing MTU. Analysed MTUs 24:167.",
        "SEW, energy segment" => "Socioeconomic welfare of the energy segment: the dispatch and transactions before the balancing MTU.",
        "SEW, combined" => "Socioeconomic welfare of the energy and balancing segments together, i.e. of the final dispatch. It gives no value to energy left in storage.",
        "Storage levels" => "State of charge in the final dispatch at the end of the MTU before the analysed period and at the end of its last MTU.",
        "Ties" => "Several dispatches can be equally optimal (e.g. discharging now and running peak later). The solver's choice is arbitrary and moves energy-segment SEW and the peak and storage trades.",
        "Curtailment" => "Available minus dispatched wind / solar in the balancing (final) dispatch.",
        "Price" => "Per MTU the volume-weighted price of the energy-segment transactions; mean and sample standard deviation across the MTUs of one run. The table then summarizes those across seeds.",
        "Trade shares" => "As in balancing_trade_quantities: the agent's net balancing trade in the MTUs where available wind fell (rose) compared with the previous clearing's forecast, over the net of all trading agents in those MTUs. Positive net = injected energy (demand: consumed less). A share can be negative or exceed 100%. Combined demand = high bid + moderate bid.",
        "Pooled share" => "The agent's net summed over all seeds over the total net summed over all seeds; less sensitive than the mean share to seeds with a small total.",
        "Columns" => "std is across seeds. P5 / P95 are of the paired difference. Differences of shares are in percentage points.",
    ]
    return DataFrame(Item=first.(rows), Interpretation=last.(rows))
end

# one box per cluster (and design) for one storage size
function Panel(df, column, storage; title, ylabel, difference=false, legend=false)
    clusters = [c for (c, s) in Cases(df) if s == storage]
    pairs = [Paired(df, c, storage) for c in clusters]
    values = difference ? [Float64.(r[!, column]) .- Float64.(f[!, column]) for (f, r) in pairs] :
             [Float64.(x[!, column]) for p in pairs for x in p]
    lo, hi = E.PaddedLimits(reduce(vcat, values); include_zero=difference)
    legend && (hi += 0.18 * (hi - lo))
    p = Plots.plot(; E.panel_style()..., title=title, ylabel=ylabel, titlefontsize=10, xlims=(0.4, length(clusters) + 0.6),
        ylims=(lo, hi), xticks=(1:length(clusters), ["Cluster $c" for c in clusters]), legend=legend ? :topright : false, left_margin=8Plots.mm)
    difference && hline!(p, [0.0]; color=E.INK_SECONDARY, linewidth=1, label="")
    for (i, (fixed, rolling)) in enumerate(pairs)
        if difference
            E.AddBox!(p, i, values[i], E.INK_SECONDARY; fill_alpha=0.15)
        else
            for (x, offset, color, label) in ((fixed, -0.18, E.FIXED_COLOR, "Fixed 36"), (rolling, 0.18, E.ROLLING_COLOR, "Rolling 36"))
                boxplot!(p, fill(i + offset, nrow(x)), Float64.(x[!, column]); color=color, fillcolor=color, fillalpha=0.25, linecolor=color,
                    linewidth=1.5, markershape=:circle, markersize=3, markercolor=E.SURFACE, markerstrokecolor=color, whisker_width=:half,
                    bar_width=0.3, label=i == 1 ? label : "")
                scatter!(p, [i + offset], [mean(x[!, column])]; marker=:diamond, markersize=6, markercolor=E.INK, markerstrokecolor=E.SURFACE, label="")
            end
        end
    end
    return p
end

function Figure(df, kpis, path, heading; difference=false)
    storages = [s for s in STORAGES if any(df.storage .== s)]
    panels = [Panel(df, column, s; title="$label - $s storage", ylabel=difference ? "rolling − fixed" : "", difference=difference,
        legend=!difference && i == 1 && j == 1) for (i, (column, label)) in enumerate(kpis) for (j, s) in enumerate(storages)]
    figure = Plots.plot(panels...; layout=(length(kpis), length(storages)), size=(650 * length(storages), 330 * length(kpis) + 60),
        background_color=E.SURFACE, plot_title=heading, plot_titlefontsize=12, plot_titlefontcolor=E.INK)
    savefig(figure, path)
end

function PerformAnalysis(name::String="cluster_errors"; sweep_dir="results/sweep_$name", output_dir=joinpath(sweep_dir, "summary"))
    df = Load(sweep_dir)
    mkpath(output_dir)
    sheets = ["welfare and curtailment" => Table(df, WELFARE), "prices" => Table(df, PRICES),
        "trade shares" => Table(df, SHARES; pooled=true), "net trades" => Table(df, NETS), "interpretation" => Interpretation()]
    XLSX.writetable(joinpath(output_dir, "cluster_error_sweep.xlsx"), sheets...; overwrite=true)

    key = "(boxes: quartiles; ◆: mean)"
    Figure(df, SEW, joinpath(output_dir, "sew_difference.png"), "SEW, rolling − fixed, paired by seed $key"; difference=true)
    Figure(df, STORAGE_LEVELS, joinpath(output_dir, "storage_levels.png"), "Storage levels across error realizations $key")
    Figure(df, CURTAILMENT, joinpath(output_dir, "curtailment.png"), "Curtailment across error realizations $key")
    Figure(df, PRICES, joinpath(output_dir, "prices.png"), "Price statistics across error realizations $key")
    for (segment, label) in SEGMENTS
        kpis = ["$(t)_share_$(segment)_pct" => "$tl (%)" for (t, tl) in TRADERS]
        Figure(df, kpis, joinpath(output_dir, "trade_shares_wind_$segment.png"), "Share of trades in $label $key")
    end
    println("cluster error sweep summary written to $output_dir ($(nrow(df)) rows)")
    return sheets
end

end;
