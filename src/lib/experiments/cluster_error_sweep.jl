# Runs the fixed 36 and rolling 36 designs of an experiment cluster against many wind forecast error realizations
# (demand not locked in the balancing MTU) and records, per seed and design:
#   - SEW of the energy segment, and the combined SEW of the energy and balancing segments (the final dispatch)
#   - storage state of charge entering the analysed MTUs and at the end of the last one (neither SEW values it)
#   - wind and solar spillage (curtailment) in the balancing dispatch
#   - mean and standard deviation, across MTUs, of the per-MTU volume-weighted price of the energy transactions
#     (PostAnalysisWeightedPrice, as in the cluster weighted price analysis)
#   - net balancing trades and shares of trades in the wind-decrease / wind-increase MTUs for peak, demand (each
#     segment and combined) and storage (PostAnalysisBalancingTradeQuantities, as in balancing_trade_quantities)
# Errors come from the generator of ErrorRealizationSweep: seed s gives the same realization to every cluster,
# storage size and design, so fixed and rolling are compared pairwise.
#
# Output under results/sweep_cluster_errors/cluster{c}_{small|large}/: kpis.csv (one row per seed and design),
# progress.log, failures.log. A rerun skips the seeds already in kpis.csv. Summaries and figures:
# src/lib/post_analysis/analyses/post_analysis_cluster_error_sweep.jl
#
# Run one cluster and storage size (one process at a time - memory):
#   julia --project=. src/lib/experiments/cluster_error_sweep.jl <cluster> <small|large> [first_seed] [n_seeds] [name]
# name (default cluster_errors) picks the output folder results/sweep_{name}/.

module ClusterErrorSweep

using DataFrames, CSV, Printf

include("./error_realization_sweep.jl")
include("../post_analysis/analyses/post_analysis_balancing_trade_quantities.jl")
include("../post_analysis/analyses/post_analysis_weighted_price.jl")
include("../post_analysis/analyses/post_analysis_cluster_common.jl")

const S = ErrorRealizationSweep
const MDS = S.ClearMarket.MarketDataStorage
const B = PostAnalysisBalancingTradeQuantities
const W = PostAnalysisWeightedPrice
const CC = PostAnalysisClusterCommon

const DESIGNS = ["fixed", "rolling"]
const STORAGE_SUFFIX = Dict(CC.STORAGE_VARIANTS)
# column prefix => agents summed into it
const TRADERS = ["peak" => ["5G_Peak"], "demand_high" => ["1D_HighBid"], "demand_moderate" => ["2D_ModerateBid"],
    "demand" => ["1D_HighBid", "2D_ModerateBid"], "storage" => ["Storage"]]
const SEGMENTS = ["decrease" => (B.RESPONSE_TO_FALL, B.UP_SHARE), "increase" => (B.RESPONSE_TO_RISE, B.DOWN_SHARE)]

ConfigFile(cluster, design, storage) =
    "src/configs/experiments/Cluster$(cluster)_$(design)_36_$(CC.CLUSTER_RANGES[cluster])$(STORAGE_SUFFIX[storage]).yaml"

# mtu => available wind in the MTU's own clearing minus the forecast of it in the clearing one MTU earlier: the in-memory
# counterpart of PostAnalysisBalancingTradeQuantities.WindForecastChange (which reads the RAW exports)
function WindForecastChange(marketresult, time_range)
    column = Symbol("Q_$(B.WIND_AGENT)")
    by_clearing = Dict{Int,DataFrame}()
    for r in marketresult.Results
        haskey(by_clearing, r.TimeCleared) && error("more than one clearing at MTU $(r.TimeCleared)")
        by_clearing[r.TimeCleared] = r.DecisionVariables
    end
    final = MDS.GetFinalDispatchDecisions(marketresult)
    delta = Dict{Int,Float64}()
    for row in eachrow(final)
        t = row.mtu
        (time_range.start <= t <= time_range.stop) || continue
        before = by_clearing[t-1]
        delta[t] = B.snap(Float64(row[column]) - Float64(only(before[before.mtu.==t, column])))
    end
    length(delta) == length(time_range) || error("wind forecast change found for $(length(delta)) of $(length(time_range)) MTUs")
    return delta
end

function Kpis(marketresult, config, time_range)
    transactions = MDS.GetTransactions(marketresult)
    energy = MDS.GetEnergyEconomicIndicatorsForRange(marketresult, time_range).economic_indicators
    combined = MDS.GetEconomicIndicatorsForRange(marketresult, time_range).economic_indicators
    final = MDS.GetFinalDispatchDecisionsForRange(marketresult, time_range)
    start_soc = MDS.OpeningSOC(MDS.GetFinalDispatchDecisions(marketresult), time_range)
    start_soc === nothing && error("no SOC for the MTU before $time_range")
    all(final.Segment .== "Balancing") || error("final dispatch includes non-balancing rows - spillage assumes a locked design")
    prices = W.WeightedPriceByMTU(transactions, time_range, :energy)
    price = W.PriceSummary(prices.price)
    dA = WindForecastChange(marketresult, time_range)
    trades = B.BalancingTradeQuantities(transactions, time_range; wind_forecast_change=dA)

    row = Pair{Symbol,Any}[
        :sew => Float64(energy[1, S.SEW]),
        :combined_sew => Float64(combined[1, S.SEW]),
        :start_soc => MDS.snap0(Float64(start_soc)),
        :end_soc => MDS.snap0(Float64(only(final[final.mtu.==time_range.stop, :SOC]))),
        :wind_spillage => MDS.snap0(sum(final[!, "Q_6G_Wind"] .- final[!, "6G_Wind"])),
        :solar_spillage => MDS.snap0(sum(final[!, "Q_7G_Solar"] .- final[!, "7G_Solar"])),
        :price_mean => price[1],
        :price_std => price[3],
        :price_mtus => Int(price[6]),
    ]
    for (segment, (net_metric, share_metric)) in SEGMENTS
        change = collect(values(dA))
        selected = segment == "decrease" ? filter(<(0), change) : filter(>(0), change)
        push!(row, Symbol("wind_$(segment)_mtus") => length(selected))
        push!(row, Symbol("wind_$(segment)_change_mwh") => sum(selected; init=0.0))
        # the share denominator: the net of all trading agents in these MTUs
        total = sum(trades[a][net_metric] for a in B.AGENTS if a != B.WIND_AGENT)
        push!(row, Symbol("total_net_$(segment)_mwh") => total)
        for (name, agents) in TRADERS
            net = sum(trades[a][net_metric] for a in agents)
            push!(row, Symbol("$(name)_net_$(segment)_mwh") => net)
            # shares have a common denominator, so a combined share is the sum of the agents' shares
            push!(row, Symbol("$(name)_share_$(segment)_pct") => sum(trades[a][share_metric] for a in agents))
        end
    end
    return (; row...)
end

function RunSeed(design, seed, time_range)
    config = design.config
    errors = S.WindErrorsForSeed(config, length(design.time_period_range), design.longest, seed)
    (marketresult, n_non_optimal) = S.ClearRealization(design, errors)
    n_non_optimal == 0 || error("$n_non_optimal clearing(s) not OPTIMAL")
    return Kpis(marketresult, config, time_range)
end

AnalysisRange(config) = S.ClearMarket.DataImporter.sample_time_range(config[:timePeriodsPerDay], config[:clearForDays],
    config[:samplePeriodExcludeSpinUp], config[:samplePeriodExcludeEnd])

# the model building and indicator code print for every clearing; keep that out of the log
Quietly(f) = redirect_stdout(f, devnull)

function LoadDesigns(cluster, storage, sweep_id)
    designs = Dict(d => Quietly(() -> S.LoadDesign(ConfigFile(cluster, d, storage), sweep_id, d)) for d in DESIGNS)
    for (d, design) in designs
        get(design.config, :lockDemand, false) === true && error("$d design locks demand")
    end
    designs["fixed"].config[:noiseLevel] == designs["rolling"].config[:noiseLevel] || error("noiseLevel differs between the designs")
    return designs
end

function Run(cluster::Int, storage::String; first_seed::Int=1000, n_seeds::Int=100, name::String="cluster_errors")
    sweep_id = "sweep_$name/cluster$(cluster)_$storage"
    out_dir = "results/$sweep_id"
    mkpath(out_dir)
    kpis_path, progress_log, failure_log = "$out_dir/kpis.csv", "$out_dir/progress.log", "$out_dir/failures.log"
    designs = LoadDesigns(cluster, storage, sweep_id)
    time_range = AnalysisRange(designs["fixed"].config)

    done = isfile(kpis_path) ? Set(CSV.read(IOBuffer(read(kpis_path)), DataFrame).seed) : Set{Int}()
    pending = [s for s in first_seed:(first_seed+n_seeds-1) if !(s in done)]
    S.LogLine(progress_log, "cluster $cluster $storage storage, MTUs $time_range: $(length(done)) seeds done, $(length(pending)) to run")
    for seed in pending
        started = time()
        try
            rows = Quietly() do
                [merge((seed=seed, cluster=cluster, storage=storage, design=d), RunSeed(designs[d], seed, time_range)) for d in DESIGNS]
            end
            # both designs of a seed are written together, so a seed in the file is complete
            exists = isfile(kpis_path)
            CSV.write(kpis_path, DataFrame(rows); append=exists, writeheader=!exists)
            S.LogLine(progress_log, @sprintf("seed %d done in %.0f s: rolling - fixed SEW %+.0f €, wind spillage %+.0f MWh", seed, time() - started,
                rows[2].sew - rows[1].sew, rows[2].wind_spillage - rows[1].wind_spillage))
        catch e
            e isa InterruptException && rethrow()
            S.LogLine(failure_log, "seed $seed failed: $(first(sprint(showerror, e), 500))")
        end
        flush(stdout)
        GC.gc()
    end
    println("cluster $cluster $storage storage finished: $out_dir")
end

end;

if abspath(PROGRAM_FILE) == @__FILE__
    ClusterErrorSweep.Run(parse(Int, ARGS[1]), ARGS[2];
        first_seed=length(ARGS) >= 3 ? parse(Int, ARGS[3]) : 1000, n_seeds=length(ARGS) >= 4 ? parse(Int, ARGS[4]) : 100,
        name=length(ARGS) >= 5 ? ARGS[5] : "cluster_errors")
end
