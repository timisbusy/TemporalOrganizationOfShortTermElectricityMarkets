# How much of the trading in the balancing segment is only there because several solutions are equally optimal?
# For one wind forecast error seed, runs the fixed 36 and rolling 36 designs of the experiment clusters (the setup of
# ClusterErrorSweep) and measures every balancing MTU t of the analysed range:
#   - the balancing trade of each responder against the previous clearing's plan for t, positive = energy injected: peak,
#     storage, the two demand segments (a consumption reduction injects) and wind spillage (less spillage injects).
#     Together they add up to minus the wind forecast change dA.
#   - swap volume: energy one responder sells while another buys it back, (sum of |trades| - |dA|) / 2
#   - same price: the balancing price of t equals the price of t in the previous clearing and the balancing clearing's
#     price of t+1 (same_price_next), or of any later MTU of its window (same_price_later)
#   - required swap volume: that of the same clearing re-solved to minimize the sum of the responders' |trades| in t
#     while keeping welfare within 0.01 EUR of the optimum. The rest is excess swap volume: it exists only because of
#     which of the optimal solutions the solver returned.
# The re-solve happens after the clearing's result is stored, so the simulation itself is unchanged. It judges each
# clearing on its own, given the history the solver's choices produced; it is not a run with a different tie-break.
#
# One seed, all clusters and storage sizes - output under results/balancing_churn/seed{s}/: mtus.csv (one row per
# cluster, storage, design and MTU), summary.csv:
#   julia --project=. src/lib/experiments/balancing_churn.jl [seed]
# Many seeds of one cluster and storage size (one process at a time - memory) - output under
# results/balancing_churn/seeds/cluster{c}_{small|large}/: summary.csv (one row per seed and design), mtus.csv,
# progress.log, failures.log. A rerun skips the seeds already in summary.csv:
#   julia --project=. src/lib/experiments/balancing_churn.jl <cluster> <small|large> <first_seed> <n_seeds>
# Summary of the many-seed runs: src/lib/post_analysis/analyses/post_analysis_balancing_churn.jl

module BalancingChurn

using DataFrames, CSV, JuMP, Printf

include("./cluster_error_sweep.jl")

const C = ClusterErrorSweep
const CM = C.S.ClearMarket
const MDS = CM.MarketDataStorage

const PEAK, WIND = "5G_Peak", "6G_Wind"
const DEMANDS = ["1D_HighBid", "2D_ModerateBid"]
const RESPONDERS = [:peak, :storage, :demand_high, :demand_moderate, :spillage]
const WELFARE_TOLERANCE = 0.01 # EUR
const PRICE_TOLERANCE = 0.01   # EUR/MWh

# responder => injection of a dispatch of MTU t; values are numbers (a stored plan) or JuMP expressions (a model)
Injections(peak, storage, demand_high, demand_moderate, available_wind, wind) =
    (peak=peak, storage=storage, demand_high=-demand_high, demand_moderate=-demand_moderate, spillage=-(available_wind - wind))

PlanInjections(r) = Injections(r[PEAK], r.StorageDischarge - r.StorageCharge, r[DEMANDS[1]], r[DEMANDS[2]], r["Q_$WIND"], r[WIND])

# the balancing trades in MTU t of the welfare-equivalent solution with the least trading; m is solved and its result stored
function LeastTrades(m, t, plan, available_wind)
    v = m.ext[:variables]
    new = Injections(v[:Qg][PEAK, t], v[:Qdis][t] - v[:Qch][t], v[:Qd][DEMANDS[1], t], v[:Qd][DEMANDS[2], t], available_wind, v[:Qg][WIND, t])
    best = objective_value(m)
    welfare = objective_function(m)
    @constraint(m, welfare >= best - WELFARE_TOLERANCE)
    size = @variable(m, [RESPONDERS], lower_bound = 0)
    for k in RESPONDERS
        trade = new[k] - plan[k]
        @constraint(m, size[k] >= trade)
        @constraint(m, size[k] >= -trade)
    end
    @objective(m, Min, sum(size))
    optimize!(m)
    termination_status(m) == CM.MathOptInterface.OPTIMAL || error("least-trade re-solve at MTU $t: $(termination_status(m))")
    return NamedTuple(k => value(new[k]) - plan[k] for k in RESPONDERS)
end

RowAt(decisions, t) = only(eachrow(decisions[decisions.mtu.==t, :]))

function RunDesign(design, seed)
    config = design.config
    config[:wind_forecast_errors] = C.S.WindErrorsForSeed(config, length(design.time_period_range), design.longest, seed)
    time_range = C.AnalysisRange(config)
    sequence = CM.MarketSequence.GenerateMarketSequence(config[:marketSequence], design.time_period_range)
    results = MDS.MakeMarketResultContainer()
    initialization = Dict(:SOC => config[:batteryStorage]["initialSOC"] * config[:batteryStorage]["energyCapacity"],
        :Q_gen => Dict{String,Float64}((g, float(c["initialQuantity"])) for (g, c) in config[:dispatchableGenerators]))
    rows = NamedTuple[]
    for t in design.time_period_range
        t < config[:skipEarlyAuctions] && continue
        for market in CM.MarketSequence.GetMarketsForMTU(sequence, t)
            m = CM.GetModel(config).build(t, results, initialization, config, market)
            optimize!(m)
            termination_status(m) == CM.MathOptInterface.OPTIMAL || error("clearing at MTU $t: $(termination_status(m))")
            MDS.AddMarketResult!(results, m, t, market[:name])
            t in time_range || continue
            previous, current = results.Results[end-1], results.Results[end]
            previous.TimeCleared == t - 1 || error("no clearing one MTU before $t")
            before, after = RowAt(previous.DecisionVariables, t), RowAt(current.DecisionVariables, t)
            plan = PlanInjections(before)
            cleared = PlanInjections(after)
            trades = NamedTuple(k => cleared[k] - plan[k] for k in RESPONDERS)
            dA = after["Q_$WIND"] - before["Q_$WIND"]
            abs(sum(trades) + dA) < 1e-3 || error("balancing trades at MTU $t do not offset the wind change: $(sum(trades)) vs $dA")
            later = current.DecisionVariables[current.DecisionVariables.mtu.>t, :]
            price_next = RowAt(later, t + 1).price
            same_previous = abs(after.price - before.price) < PRICE_TOLERANCE
            least = LeastTrades(m, t, plan, after["Q_$WIND"])
            swap(x) = max(MDS.snap0((sum(abs, x) - abs(dA)) / 2), 0.0)
            push!(rows, merge((mtu=t, wind_change=MDS.snap0(dA), price_before=before.price, price_after=after.price, price_next=price_next,
                    same_price_next=same_previous && abs(price_next - after.price) < PRICE_TOLERANCE,
                    same_price_later=same_previous && any(abs.(later.price .- after.price) .< PRICE_TOLERANCE),
                    swap=swap(trades), required_swap=swap(least)),
                NamedTuple(Symbol("trade_$k") => MDS.snap0(trades[k]) for k in RESPONDERS),
                NamedTuple(Symbol("least_$k") => MDS.snap0(least[k]) for k in RESPONDERS)))
        end
    end
    combined = MDS.GetEconomicIndicatorsForRange(results, time_range).economic_indicators[1, C.S.SEW]
    return DataFrame(rows), Float64(combined)
end

function Summarize(x)
    swap, required = sum(x.swap), sum(x.required_swap)
    share(flag) = swap > 0 ? 100 * sum(x.swap[flag]) / swap : missing
    nets = NamedTuple(Symbol("$(p)_$k") => sum(x[!, "$(p)_$k"]) for p in ("trade", "least") for k in RESPONDERS)
    # the same nets in the wind-decrease and wind-increase MTUs
    by_wind = NamedTuple(Symbol("$(p)_$(k)_$segment") => sum(x[selected, "$(p)_$k"]; init=0.0)
                         for (segment, selected) in (("decrease", x.wind_change .< 0), ("increase", x.wind_change .> 0))
                         for p in ("trade", "least") for k in RESPONDERS)
    return merge((mtus=nrow(x), abs_wind_change=sum(abs, x.wind_change), swap=swap, required_swap=required,
            excess_swap=swap - required, excess_swap_pct=swap > 0 ? 100 * (swap - required) / swap : missing,
            same_next_mtus=count(x.same_price_next), same_next_swap_pct=share(x.same_price_next),
            same_later_mtus=count(x.same_price_later), same_later_swap_pct=share(x.same_price_later),
            excess_swap_in_same_next=sum(x.swap[x.same_price_next] .- x.required_swap[x.same_price_next]),
            excess_swap_outside_same_next=sum(x.swap[.!x.same_price_next] .- x.required_swap[.!x.same_price_next])), nets, by_wind)
end

function Run(seed::Int=1000; clusters=(1, 3, 6), storages=("small", "large"))
    out_dir = "results/balancing_churn/seed$seed"
    mkpath(out_dir)
    all_rows = DataFrame()
    summary = NamedTuple[]
    for cluster in clusters, storage in storages
        designs = C.Quietly(() -> C.LoadDesigns(cluster, storage, "balancing_churn/seed$seed/cluster$(cluster)_$storage"))
        for name in C.DESIGNS
            (rows, combined) = C.Quietly(() -> RunDesign(designs[name], seed))
            id = (cluster=cluster, storage=storage, design=name)
            append!(all_rows, hcat(DataFrame(fill(id, nrow(rows))), rows))
            s = merge(id, (combined_sew=combined,), Summarize(rows))
            push!(summary, s)
            @printf("cluster %d %s %s: swap volume %.0f MWh, required %.0f, excess %.0f%%\n", cluster, storage, name, s.swap, s.required_swap, s.excess_swap_pct)
            flush(stdout)
        end
        CSV.write("$out_dir/mtus.csv", all_rows)
        CSV.write("$out_dir/summary.csv", DataFrame(summary))
        GC.gc()
    end
    println("balancing churn results written to $out_dir")
    return DataFrame(summary)
end

function RunSeeds(cluster::Int, storage::String; first_seed::Int=1000, n_seeds::Int=100)
    id = "balancing_churn/seeds/cluster$(cluster)_$storage"
    out_dir = "results/$id"
    mkpath(out_dir)
    summary_path, mtus_path, progress_log, failure_log = ("$out_dir/$f" for f in ("summary.csv", "mtus.csv", "progress.log", "failures.log"))
    designs = C.Quietly(() -> C.LoadDesigns(cluster, storage, id))
    done = isfile(summary_path) ? Set(CSV.read(IOBuffer(read(summary_path)), DataFrame).seed) : Set{Int}()
    pending = [s for s in first_seed:(first_seed+n_seeds-1) if !(s in done)]
    C.S.LogLine(progress_log, "cluster $cluster $storage storage: $(length(done)) seeds done, $(length(pending)) to run")
    append(path, df) = (exists = isfile(path); CSV.write(path, df; append=exists, writeheader=!exists))
    for seed in pending
        started = time()
        try
            summary = NamedTuple[]
            mtus = DataFrame()
            for name in C.DESIGNS
                (rows, combined) = C.Quietly(() -> RunDesign(designs[name], seed))
                key = (seed=seed, cluster=cluster, storage=storage, design=name)
                append!(mtus, hcat(DataFrame(fill(key, nrow(rows))), rows))
                push!(summary, merge(key, (combined_sew=combined,), Summarize(rows)))
            end
            # the summary last, both designs together: a seed in it is complete
            append(mtus_path, mtus)
            append(summary_path, DataFrame(summary))
            C.S.LogLine(progress_log, @sprintf("seed %d done in %.0f s: excess swap volume fixed %.0f MWh, rolling %.0f MWh", seed, time() - started,
                summary[1].excess_swap, summary[2].excess_swap))
        catch e
            e isa InterruptException && rethrow()
            C.S.LogLine(failure_log, "seed $seed failed: $(first(sprint(showerror, e), 500))")
        end
        flush(stdout)
        GC.gc()
    end
    println("cluster $cluster $storage storage finished: $out_dir")
end

end;

if abspath(PROGRAM_FILE) == @__FILE__
    if length(ARGS) <= 1
        BalancingChurn.Run(isempty(ARGS) ? 1000 : parse(Int, ARGS[1]))
    else
        BalancingChurn.RunSeeds(parse(Int, ARGS[1]), ARGS[2]; first_seed=parse(Int, ARGS[3]), n_seeds=parse(Int, ARGS[4]))
    end
end
