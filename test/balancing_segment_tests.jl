using DataFrames
using JuMP
using XLSX

# see two_stage_model_tests.jl for why ClearMarket is include-guarded
if !isdefined(Main, :ClearMarket)
	include("../src/lib/market_clearers/clear_market.jl")
end
using .ClearMarket.MarketDataStorage
using .ClearMarket.LatestMarketModel
using .ClearMarket.TwoStageMarketModel
using .ClearMarket.StorageMipMarketModel

# the restrict_mtu1_trading lock names these three generators, so the fixture has to define them
function balancing_segment_fixture(; restrict, override=false, look_ahead=0, locked=nothing, window=3)
	demand_profile = DataFrame(mtu=0:20, Value=fill(8.0, 21))
	solar_profile = DataFrame(mtu=0:20, Value=fill(1.0, 21))
	data = Dict{Symbol,Any}(
		:dispatchableGenerators => Dict{String,Any}(
			"3G_Base" => Dict{String,Any}("bidPrice" => 20.0, "capacity" => 10.0, "rampRate" => 100.0, "initialQuantity" => 0.0, "emissionFactor" => 500.0),
			"4G_Shoulder" => Dict{String,Any}("bidPrice" => 50.0, "capacity" => 10.0, "rampRate" => 100.0, "initialQuantity" => 0.0, "emissionFactor" => 500.0),
			# not named in the lock, so it can cover the demand increase in a locked first MTU
			"5G_Peak" => Dict{String,Any}("bidPrice" => 80.0, "capacity" => 10.0, "rampRate" => 100.0, "initialQuantity" => 0.0, "emissionFactor" => 500.0),
		),
		:variableGenerators => Dict{String,Any}("7G_Solar" => Dict{String,Any}("bidPrice" => 0.0, "capacity" => 2.0, "profile" => solar_profile)),
		:demandSegments => Dict{String,Any}("D" => Dict{String,Any}("bidPrice" => 100.0, "profile" => demand_profile)),
		:batteryStorage => Dict{String,Any}("energyCapacity" => 0.0, "powerCapacity" => 0.0, "efficiency" => 0.9, "initialSOC" => 0.0, "endSOC" => 0.0),
		:timePeriodsPerDay => 24,
		:windOffset => 0,
		:optimizationModelConfig => Dict{String,Any}("demand_adjust" => true, "ex_post_transactions" => false, "restrict_mtu1_trading" => restrict),
	)
	initialization = Dict(:SOC => 0.0, :Q_gen => Dict("3G_Base" => 0.0, "4G_Shoulder" => 0.0, "5G_Peak" => 0.0, "7G_Solar" => 0.0))
	market = Dict{Symbol,Any}(:name => "TestMarket", :lookAheadDistance => look_ahead, :optimizationWindow => window, :enforceRampRates => false, :overrideMTU1Restriction => override)
	locked === nothing || (market[:lockedMTUs] = locked)
	return (data, initialization, market, demand_profile)
end

# clears t = 0, 1, 2 with the given model builder, returns the container. Demand rises at each later
# clearing's first MTU, which the locked generators can't follow - so something has to trade in the
# balancing MTU.
function clear_sequence(build, fixture; times=0:2)
	(data, initialization, market, demand_profile) = fixture
	container = MarketDataStorage.MakeMarketResultContainer()
	for t in times
		t > 0 && (demand_profile[demand_profile.mtu .== t, :Value] .= 12.0)
		m = build(t, container, initialization, data, market)
		optimize!(m)
		MarketDataStorage.AddMarketResult!(container, m, t, "TestMarket")
	end
	return container
end

models = [("LatestMarketModel", LatestMarketModel.build), ("TwoStageMarketModel", TwoStageMarketModel.build), ("StorageMipMarketModel", StorageMipMarketModel.build)]

for (model_name, build) in models
	@testset "Balancing/energy segment: $model_name" begin

		@testset "locked run tags the first MTU of every clearing after the first" begin
			fixture = balancing_segment_fixture(restrict=true)
			container = clear_sequence(build, fixture)

			# the first clearing has nothing to lock against; later ones lock their first MTU
			@test [mr.LockedMTUs for mr in container.Results] == [nothing, 1:1, 2:2]

			tx = MarketDataStorage.GetTransactions(container)
			@test "Segment" in names(tx)
			@test names(tx)[end] == "Segment"
			@test Set(tx.Segment) <= Set(["Balancing", "Energy"])

			# Balancing is exactly the rows at the clearing MTU of a locked clearing
			balancing = tx[tx.Segment .== "Balancing", :]
			@test nrow(balancing) > 0
			@test all(balancing[!, "Market Time Unit"] .== balancing[!, "Clearing MTU"])
			@test all(balancing[!, "Clearing MTU"] .> 0)
			locked_rows = (tx[!, "Market Time Unit"] .== tx[!, "Clearing MTU"]) .& (tx[!, "Clearing MTU"] .> 0)
			@test (tx.Segment .== "Balancing") == locked_rows

			# the lock itself: the locked generators make no adjustment in their balancing rows
			@test !any(in.(balancing.Agent, Ref(["3G_Base", "4G_Shoulder", "7G_Solar"])))

			# partition: balancing and energy together are every transaction, none twice
			energy = tx[tx.Segment .== "Energy", :]
			@test nrow(balancing) + nrow(energy) == nrow(tx)
			@test sum(balancing[!, "Quantity (MWh)"]) + sum(energy[!, "Quantity (MWh)"]) ≈ sum(tx[!, "Quantity (MWh)"])
		end

		@testset "unlocked runs are all Energy" begin
			for fixture in (balancing_segment_fixture(restrict=false), balancing_segment_fixture(restrict=true, override=true))
				container = clear_sequence(build, fixture)
				@test all(isnothing, [mr.LockedMTUs for mr in container.Results])
				@test all(MarketDataStorage.GetTransactions(container).Segment .== "Energy")
			end
		end

		@testset "a lock with a window that does not start at the clearing MTU fails loudly" begin
			fixture = balancing_segment_fixture(restrict=true, look_ahead=2)
			# the first clearing is never locked, so the failure comes with the second
			@test_throws ErrorException clear_sequence(build, fixture)
		end

		@testset "lockedMTUs = N locks the first N MTUs of every clearing after the first" begin
			for n in (1, 2, 3)
				fixture = balancing_segment_fixture(restrict=false, locked=n)
				container = clear_sequence(build, fixture; times=0:3)
				@test [mr.LockedMTUs for mr in container.Results] == [nothing, (1:n), (2:(1 + n)), (3:(2 + n))]

				tx = MarketDataStorage.GetTransactions(container)
				locked_rows = [row["Clearing MTU"] > 0 && row["Clearing MTU"] <= row["Market Time Unit"] < row["Clearing MTU"] + n for row in eachrow(tx)]
				@test (tx.Segment .== "Balancing") == locked_rows
				balancing = tx[tx.Segment .== "Balancing", :]
				@test !any(in.(balancing.Agent, Ref(["3G_Base", "4G_Shoulder", "7G_Solar"])))
			end
		end

		@testset "lockedMTUs = 0 locks nothing, even with restrict_mtu1_trading off the table" begin
			container = clear_sequence(build, balancing_segment_fixture(restrict=false, locked=0))
			@test all(isnothing, [mr.LockedMTUs for mr in container.Results])
			@test all(MarketDataStorage.GetTransactions(container).Segment .== "Energy")
		end

		@testset "lockedMTUs = 1 matches the restrict_mtu1_trading lock" begin
			legacy = clear_sequence(build, balancing_segment_fixture(restrict=true))
			explicit = clear_sequence(build, balancing_segment_fixture(restrict=false, locked=1))
			@test [mr.LockedMTUs for mr in legacy.Results] == [mr.LockedMTUs for mr in explicit.Results]
			a = MarketDataStorage.GetTransactions(legacy)
			b = MarketDataStorage.GetTransactions(explicit)
			@test a == b
		end

		@testset "a lock longer than the optimization window is rejected" begin
			@test_throws ErrorException clear_sequence(build, balancing_segment_fixture(restrict=false, locked=4))
		end
	end
end

if !isdefined(Main, :BalancingEnergySplit)
	include("../src/lib/post_analysis/balancing_energy/balancing_energy_split.jl")
end

@testset "BalancingEnergySplit analysis" begin
	container = clear_sequence(LatestMarketModel.build, balancing_segment_fixture(restrict=true))
	tx = MarketDataStorage.GetTransactions(container)

	@testset "SplitSegments partitions the transactions" begin
		(balancing, energy) = BalancingEnergySplit.SplitSegments(tx)
		@test nrow(balancing) > 0 && nrow(energy) > 0
		@test nrow(balancing) + nrow(energy) == nrow(tx)
		@test all(balancing.Segment .== "Balancing") && all(energy.Segment .== "Energy")

		(b2, e2) = BalancingEnergySplit.SplitSegments(tx; time_range=1:1)
		@test all(vcat(b2, e2)[!, "Market Time Unit"] .== 1)
	end

	@testset "runs without a Segment column are rejected" begin
		@test_throws String BalancingEnergySplit.SplitSegments(select(tx, Not("Segment")))
	end

	@testset "PerformAnalysis writes the split tables and a summary" begin
		mktempdir() do dir
			case_path = joinpath(dir, "case")
			mkpath(case_path)
			XLSX.writetable(joinpath(case_path, "transactions.xlsx"), "data" => tx)
			output_base = joinpath(dir, "out")
			summary = BalancingEnergySplit.PerformAnalysis(Dict("Case A" => case_path); output_base=output_base)
			out = joinpath(output_base, "post_analysis_balancing_energy_split")
			@test isfile(joinpath(out, "transactions_balancing_case_a.xlsx"))
			@test isfile(joinpath(out, "transactions_energy_case_a.xlsx"))
			@test isfile(joinpath(out, "balancing_energy_summary.xlsx"))
			rows(segment) = summary[(summary.Indicator .== "Transactions") .& (summary."Agent Type" .== "All") .& (summary.Segment .== segment), "Case A"][1]
			@test rows("Balancing") + rows("Energy") == rows("Total") == nrow(tx)
		end
	end
end

if !isdefined(Main, :BalancingEnergySEW)
	include("../src/lib/post_analysis/balancing_energy/balancing_energy_sew.jl")
end

@testset "Energy-only final dispatch decisions and SEW by segment" begin
	container = clear_sequence(LatestMarketModel.build, balancing_segment_fixture(restrict=true))
	final = MarketDataStorage.GetFinalDispatchDecisions(container)
	energy = MarketDataStorage.GetEnergyFinalDispatchDecisions(container)
	tx = MarketDataStorage.GetTransactions(container)
	agents = ["D", "3G_Base", "4G_Shoulder", "5G_Peak", "7G_Solar"]

	@testset "decision variables carry the Segment of each row" begin
		# clearing t >= 1 locks its first MTU t, so the final row of every delivered MTU t >= 1 is a balancing row
		@test all(r.Segment == (r.mtu in (1, 2) ? "Balancing" : "Energy") for r in eachrow(final))
	end

	@testset "energy table has one row per MTU, none of them balancing" begin
		@test sort(energy.mtu) == sort(final.mtu)
		@test all(energy.Segment .== "Energy")
		@test "FinalAuctionPrice" in names(energy)
	end

	@testset "energy row of a balancing MTU is the dispatch from before the balancing clearing" begin
		for mtu in (1, 2), agent in agents
			@test energy[energy.mtu .== mtu, agent][1] ≈ final[final.mtu .== mtu, "Q_prev_$agent"][1]
		end
		# an MTU that was never a balancing MTU is unchanged
		for agent in agents
			@test energy[energy.mtu .== 0, agent][1] ≈ final[final.mtu .== 0, agent][1]
		end
	end

	@testset "an MTU with only balancing rows is rejected" begin
		only_balancing = [DataFrame(mtu=[5], price=[1.0], Segment=["Balancing"])]
		@test_throws String MarketDataStorage.EnergyFinalDispatchDecisions(only_balancing)
		@test_throws String MarketDataStorage.EnergyFinalDispatchDecisions([DataFrame(mtu=[5], price=[1.0])])
	end

	@testset "SEW by segment reconciles" begin
		E = BalancingEnergySEW
		agent_map = Dict(E.HelperModelResults.AGENT_DEMAND => ["D"], E.HelperModelResults.AGENT_GENERATOR => ["3G_Base", "4G_Shoulder", "5G_Peak", "7G_Solar"])
		result = E.SewBySegment(final, energy, tx, agent_map, 0:4) # throws if energy + balancing != total
		sew = result.values[result.indicator_names[1]]
		@test sew["Total"] ≈ sew["Energy"] + sew["Balancing"]
		# demand rises by 4 at each of the two balancing MTUs, bid 100, covered by the peaker at 80
		@test sew["Balancing"] ≈ 2 * 4 * (100 - 80)
		@test ismissing(result.values[result.indicator_names[7]]["Energy"]) && ismissing(result.values[result.indicator_names[7]]["Balancing"]) # imbalance energy: Total only
		@test ismissing(result.values["Mean Final Auction Price (€/MWh)"]["Balancing"])

		# runs from before the Segment column are rejected
		@test_throws String E.SewBySegment(select(final, Not(:Segment)), energy, tx, agent_map, 0:4)
	end

	@testset "default run exports are energy-only and have no imbalance column" begin
		E = BalancingEnergySEW
		agent_map = container.Results[1].AgentMap
		time_range = 0:4
		exported = MarketDataStorage.GetEnergyEconomicIndicatorsForRange(container, time_range)
		@test !("Imbalance Energy (MWh)" in names(exported.economic_indicators))
		@test !("Imbalance Energy (MWh)" in names(exported.mtu_economic_indicators))

		# the same calculation the post-analysis SEW / agents tables run (PostAnalysisCommon.CalculateCaseEnergyIndicators)
		energy_tx = tx[tx.Segment .== "Energy", :]
		expected = MarketDataStorage.CalculateEconomicIndicators(energy, energy_tx, agent_map, time_range)
		for name in names(exported.economic_indicators)
			@test exported.economic_indicators[1, name] ≈ expected.economic_indicators[1, name]
		end
		# isequal, not ==: a range starting at MTU 0 has no opening SOC, so the storage's SOC change is missing in both
		@test isequal(exported.agent_indicators, expected.agent_indicators)

		# and differs from the Total view: the balancing adjustment is not in it
		total = MarketDataStorage.GetEconomicIndicatorsForRange(container, time_range)
		@test exported.economic_indicators[1, "Socioeconomic Welfare (€)"] ≈ total.economic_indicators[1, "Socioeconomic Welfare (€)"] - 2 * 4 * (100 - 80)
	end
end

if !isdefined(Main, :BalancingEnergySurpluses)
	include("../src/lib/post_analysis/balancing_energy/balancing_energy_surpluses.jl")
end

@testset "Per-agent surplus by segment" begin
	S = BalancingEnergySurpluses
	container = clear_sequence(LatestMarketModel.build, balancing_segment_fixture(restrict=true))
	final = MarketDataStorage.GetFinalDispatchDecisions(container)
	energy = MarketDataStorage.GetEnergyFinalDispatchDecisions(container)
	tx = MarketDataStorage.GetTransactions(container)
	agent_map = Dict(S.HelperModelResults.AGENT_DEMAND => ["D"], S.HelperModelResults.AGENT_GENERATOR => ["3G_Base", "4G_Shoulder", "5G_Peak", "7G_Solar"])
	agents = ["D", "3G_Base", "4G_Shoulder", "5G_Peak", "7G_Solar"]

	result = S.AgentSurplusBySegment(final, energy, tx, agent_map, 0:4; agents=agents) # throws if energy + balancing != total per agent

	@testset "per-agent surpluses add up" begin
		for agent in agents
			@test result[agent]["Energy"] + result[agent]["Balancing"] ≈ result[agent]["Total"]
		end
	end

	@testset "the locked generators have no balancing surplus" begin
		for agent in ["3G_Base", "4G_Shoulder", "7G_Solar"]
			@test result[agent]["Balancing"] == 0.0
		end
	end

	@testset "demand gets the balancing welfare, the peaker is price-setting" begin
		# +4 MWh at bid 100 served by the peaker at 80, at two balancing MTUs; the peaker sets the 80 price
		@test result["D"]["Balancing"] ≈ 2 * 4 * (100 - 80)
		@test result["5G_Peak"]["Balancing"] ≈ 0.0 atol=1e-6
	end

	@testset "table has Total/Energy/Balancing per case and no Balancing % Diff" begin
		table = S.SurplusTable(["Base", "Subject"], Dict("Base" => result, "Subject" => result); agents=agents)
		@test nrow(table) == length(agents)
		@test "Subject vs Base Energy % Diff" in names(table)
		@test all(table[!, "Subject vs Base Balancing % Diff"] .== "—")
	end

	@testset "runs without a Segment column are rejected" begin
		@test_throws String S.AgentSurplusBySegment(select(final, Not(:Segment)), energy, tx, agent_map, 0:4; agents=agents)
	end
end

if !isdefined(Main, :BalancingEnergyQuantities)
	include("../src/lib/post_analysis/balancing_energy/balancing_energy_quantities.jl")
end

@testset "Quantity and gross traded volume by segment" begin
	Q = BalancingEnergyQuantities
	container = clear_sequence(LatestMarketModel.build, balancing_segment_fixture(restrict=true))
	final = MarketDataStorage.GetFinalDispatchDecisions(container)
	energy = MarketDataStorage.GetEnergyFinalDispatchDecisions(container)
	tx = MarketDataStorage.GetTransactions(container)
	agent_map = Dict(Q.BalancingEnergySEW.HelperModelResults.AGENT_DEMAND => ["D"], Q.BalancingEnergySEW.HelperModelResults.AGENT_GENERATOR => ["3G_Base", "4G_Shoulder", "5G_Peak", "7G_Solar"])
	agents = ["D", "3G_Base", "4G_Shoulder", "5G_Peak", "7G_Solar"]

	@testset "quantities add up and the balancing adjustment is the demand increase" begin
		q = Q.AgentQuantityBySegment(final, energy, tx, agent_map, 0:4; agents=agents) # throws if energy + balancing != total
		for agent in agents
			@test q[agent]["Energy"] + q[agent]["Balancing"] ≈ q[agent]["Total"]
		end
		# +4 MWh of demand at each of the two balancing MTUs, all supplied by the peaker
		@test q["D"]["Balancing"] ≈ 8.0
		@test q["5G_Peak"]["Balancing"] ≈ 8.0
		for agent in ["3G_Base", "4G_Shoulder", "7G_Solar"]
			@test q[agent]["Balancing"] == 0.0
		end
	end

	@testset "gross traded volume partitions by segment" begin
		g = Q.GrossTradedVolumeBySegment(tx, 0:4; generators=["3G_Base", "4G_Shoulder", "5G_Peak", "7G_Solar"])
		for (agent, by_segment) in g
			@test by_segment["Energy"] + by_segment["Balancing"] ≈ by_segment["Total"]
		end
		@test g["5G_Peak"]["Balancing"] ≈ 8.0
		@test g["3G_Base"]["Balancing"] == 0.0
	end

	@testset "runs without a Segment column are rejected" begin
		@test_throws String Q.AgentQuantityBySegment(select(final, Not(:Segment)), energy, tx, agent_map, 0:4; agents=agents)
		@test_throws String Q.GrossTradedVolumeBySegment(select(tx, Not("Segment")), 0:4; generators=["5G_Peak"])
	end
end

@testset "Storage by segment" begin
	Q = BalancingEnergyQuantities
	(data, initialization, market, demand_profile) = balancing_segment_fixture(restrict=true)
	data[:batteryStorage] = Dict{String,Any}("energyCapacity" => 20.0, "powerCapacity" => 5.0, "efficiency" => 0.9, "initialSOC" => 0.0, "endSOC" => 0.0)
	# cheap-then-dear demand (base at 20, then shoulder at 50) so that storage has something to arbitrage
	demand_profile[demand_profile.mtu .>= 2, :Value] .= 16.0
	container = clear_sequence(LatestMarketModel.build, (data, initialization, market, demand_profile))
	final = MarketDataStorage.GetFinalDispatchDecisions(container)
	energy = MarketDataStorage.GetEnergyFinalDispatchDecisions(container)
	tx = MarketDataStorage.GetTransactions(container)
	agent_map = Dict(Q.BalancingEnergySEW.HelperModelResults.AGENT_DEMAND => ["D"], Q.BalancingEnergySEW.HelperModelResults.AGENT_GENERATOR => ["3G_Base", "4G_Shoulder", "5G_Peak", "7G_Solar"])
	storage_tx = tx[tx.Agent .== "Storage", :]

	@testset "storage revenue partitions by segment" begin
		@test nrow(storage_tx) > 0 # otherwise this testset checks nothing
		result = Q.BalancingEnergySEW.SewBySegment(final, energy, tx, agent_map, 0:4) # throws if energy + balancing != total
		rev = result.values[result.indicator_names[6]] # storage revenue
		@test rev["Total"] ≈ rev["Energy"] + rev["Balancing"]
		@test rev["Total"] ≈ sum(storage_tx[0 .<= storage_tx[!, "Market Time Unit"] .<= 4, "Quantity (MWh)"] .* storage_tx[0 .<= storage_tx[!, "Market Time Unit"] .<= 4, "Price (€/MWh)"])
	end

	@testset "storage flows: total from the final dispatch, energy from the energy-only dispatch" begin
		flows = Q.StorageFlowsBySegment(final, energy, 0:4)
		@test flows["Discharge"]["Total"] ≈ sum(final[0 .<= final.mtu .<= 4, :StorageDischarge])
		@test flows["Charge"]["Energy"] ≈ sum(energy[0 .<= energy.mtu .<= 4, :StorageCharge])
		table = Q.StorageFlowTable(["Base", "Subject"], Dict("Base" => flows, "Subject" => flows))
		@test table.Flow == ["Storage discharged", "Storage charged"]
		@test "Subject vs Base Energy % Diff" in names(table)
		@test_throws String Q.StorageFlowsBySegment(select(final, Not(:Segment)), energy, 0:4)
	end

	@testset "PerformAnalysis writes the storage_flows sheet" begin
		mktempdir() do dir
			case_path = joinpath(dir, "case")
			mkpath(case_path)
			XLSX.writetable(joinpath(case_path, "final_dispatch_decisions.xlsx"), "data" => final)
			XLSX.writetable(joinpath(case_path, "final_dispatch_decisions_energy.xlsx"), "data" => energy)
			XLSX.writetable(joinpath(case_path, "transactions.xlsx"), "data" => tx)
			result = Q.PerformAnalysis(Dict("Case A" => case_path); output_base=joinpath(dir, "out"), time_range=0:4, agent_map=agent_map, agents=["D", "3G_Base", "4G_Shoulder", "5G_Peak", "7G_Solar"], generators=["3G_Base", "4G_Shoulder", "5G_Peak", "7G_Solar"])
			@test nrow(result.storage_flows) == 2
			sheets = XLSX.sheetnames(XLSX.readxlsx(joinpath(dir, "out", "post_analysis_balancing_energy_quantities", "agent_quantities_by_segment.xlsx")))
			@test "storage_flows" in sheets
		end
	end
end

@testset "analyses reconcile when more than one MTU is locked" begin
	container = clear_sequence(LatestMarketModel.build, balancing_segment_fixture(restrict=false, locked=2); times=0:4)
	final = MarketDataStorage.GetFinalDispatchDecisions(container)
	energy = MarketDataStorage.GetEnergyFinalDispatchDecisions(container)
	tx = MarketDataStorage.GetTransactions(container)
	generators = ["3G_Base", "4G_Shoulder", "5G_Peak", "7G_Solar"]
	# every analysis module carries its own copy of the agent-type enum, so each needs a map keyed by its own
	map_for(mod) = Dict(mod.HelperModelResults.AGENT_DEMAND => ["D"], mod.HelperModelResults.AGENT_GENERATOR => generators)
	surplus_map = map_for(BalancingEnergySurpluses)
	quantity_map = Dict(BalancingEnergyQuantities.BalancingEnergySEW.HelperModelResults.AGENT_DEMAND => ["D"], BalancingEnergyQuantities.BalancingEnergySEW.HelperModelResults.AGENT_GENERATOR => generators)
	agent_map = map_for(BalancingEnergySEW)

	# each clearing t >= 1 locks t and t+1, so every MTU from 1 on is delivered through a balancing row
	@test all(r.Segment == (r.mtu >= 1 ? "Balancing" : "Energy") for r in eachrow(final) if r.mtu <= 5)
	@test all(energy.Segment .== "Energy")

	sew = BalancingEnergySEW.SewBySegment(final, energy, tx, agent_map, 0:5) # throws if energy + balancing != total
	total = sew.values[sew.indicator_names[1]]
	@test total["Total"] ≈ total["Energy"] + total["Balancing"]
	surplus = BalancingEnergySurpluses.AgentSurplusBySegment(final, energy, tx, surplus_map, 0:5; agents=["D"; generators])
	quantity = BalancingEnergyQuantities.AgentQuantityBySegment(final, energy, tx, quantity_map, 0:5; agents=["D"; generators])
	for agent in ["D"; generators]
		@test surplus[agent]["Energy"] + surplus[agent]["Balancing"] ≈ surplus[agent]["Total"]
		@test quantity[agent]["Energy"] + quantity[agent]["Balancing"] ≈ quantity[agent]["Total"]
	end
end

@testset "Storage by segment when more than one MTU is locked" begin
	Q = BalancingEnergyQuantities
	(data, initialization, market, demand_profile) = balancing_segment_fixture(restrict=false, locked=2)
	data[:batteryStorage] = Dict{String,Any}("energyCapacity" => 20.0, "powerCapacity" => 5.0, "efficiency" => 0.9, "initialSOC" => 0.0, "endSOC" => 0.0)
	demand_profile[demand_profile.mtu .>= 3, :Value] .= 16.0 # base at 20, then shoulder at 50, so storage has something to arbitrage
	container = clear_sequence(LatestMarketModel.build, (data, initialization, market, demand_profile); times=0:4)
	final = MarketDataStorage.GetFinalDispatchDecisions(container)
	energy = MarketDataStorage.GetEnergyFinalDispatchDecisions(container)
	tx = MarketDataStorage.GetTransactions(container)
	generators = ["3G_Base", "4G_Shoulder", "5G_Peak", "7G_Solar"]
	agent_map = Dict(Q.BalancingEnergySEW.HelperModelResults.AGENT_DEMAND => ["D"], Q.BalancingEnergySEW.HelperModelResults.AGENT_GENERATOR => generators)
	storage_tx = tx[tx.Agent .== "Storage", :]
	in_range = 0 .<= storage_tx[!, "Market Time Unit"] .<= 5

	@test nrow(storage_tx) > 0 # otherwise this testset checks nothing
	@test any(storage_tx.Segment .== "Balancing") # storage trades in the locked MTUs too, or the partition below is trivial

	result = Q.BalancingEnergySEW.SewBySegment(final, energy, tx, agent_map, 0:5) # throws if energy + balancing != total
	rev = result.values[result.indicator_names[6]] # storage revenue
	@test rev["Total"] ≈ rev["Energy"] + rev["Balancing"]
	@test rev["Total"] ≈ sum(storage_tx[in_range, "Quantity (MWh)"] .* storage_tx[in_range, "Price (€/MWh)"])
	balancing_rows = in_range .& (storage_tx.Segment .== "Balancing")
	@test rev["Balancing"] ≈ sum(storage_tx[balancing_rows, "Quantity (MWh)"] .* storage_tx[balancing_rows, "Price (€/MWh)"])

	flows = Q.StorageFlowsBySegment(final, energy, 0:5)
	@test flows["Discharge"]["Total"] ≈ sum(final[0 .<= final.mtu .<= 5, :StorageDischarge])
	@test flows["Charge"]["Energy"] ≈ sum(energy[0 .<= energy.mtu .<= 5, :StorageCharge])
end

@testset "Float noise in segment values is reported as zero" begin
	noise = DataFrame("Quantity (MWh)" => [1.5, -1.5 + 1e-13, 2e-13], "Price (€/MWh)" => [40.0, 40.0, 40.0])
	totals = BalancingEnergySplit.SegmentTotals(noise)
	@test totals.net_mwh == 0.0
	@test totals.net_payments == 0.0
	@test totals.rows == 3
	@test totals.gross_mwh ≈ 3.0
end

if !isdefined(Main, :PostAnalysisBalancingTradeQuantities)
	include("../src/lib/post_analysis/analyses/post_analysis_balancing_trade_quantities.jl")
end

@testset "Balancing trade quantities by agent" begin
	B = PostAnalysisBalancingTradeQuantities
	container = clear_sequence(LatestMarketModel.build, balancing_segment_fixture(restrict=true))
	tx = MarketDataStorage.GetTransactions(container)
	balancing = tx[tx.Segment .== "Balancing", :]
	@test nrow(balancing) > 0 # otherwise this testset checks nothing

	@testset "per-agent metrics are read from the balancing transactions only" begin
		quantities = B.BalancingTradeQuantities(tx, 0:10; agents=["3G_Base", "D"])
		for agent in ("3G_Base", "D")
			q = balancing[balancing.Agent .== agent, "Quantity (MWh)"]
			@test quantities[agent][B.NET] ≈ sum(q)
			@test quantities[agent][B.GROSS] ≈ sum(abs, q)
			@test quantities[agent][B.UP] + quantities[agent][B.DOWN] ≈ quantities[agent][B.NET] # supply agents
			@test quantities[agent][B.UP] - quantities[agent][B.DOWN] ≈ quantities[agent][B.GROSS]
		end
	end

	@testset "the time range scopes by delivery MTU" begin
		early = B.BalancingTradeQuantities(tx, 0:1; agents=["D"])["D"][B.GROSS]
		all_mtus = B.BalancingTradeQuantities(tx, 0:10; agents=["D"])["D"][B.GROSS]
		@test early <= all_mtus
	end

	@testset "demand agents' up and down balancing are mirrored" begin
		q = [3.0, -2.0, 5.0]
		supply = B.TradeQuantities(q)
		demand = B.TradeQuantities(q; demand=true)
		@test (supply[B.UP], supply[B.DOWN]) == (8.0, -2.0)
		@test (demand[B.UP], demand[B.DOWN]) == (2.0, -8.0) # consumption reduction is up balancing
		@test B.IsDemandAgent("1D_HighBid") && !B.IsDemandAgent("5G_Peak") && !B.IsDemandAgent("Storage")
	end

	@testset "net trades per wind segment: shares of the total of the trading agents; wind change and spillage rows" begin
		# MTU 1: wind falls by 100. Storage +80, peak +30, wind trade -110 (= dA - 10 more spillage), demand 0.
		# MTU 2: wind rises by 50. Storage -20, peak -10, demand consumes 15 more, wind trade 45 (5 more spillage).
		net = Dict("Storage" => Dict(1 => 80.0, 2 => -20.0), "5G_Peak" => Dict(1 => 30.0, 2 => -10.0),
			"1D_HighBid" => Dict(2 => 15.0), "6G_Wind" => Dict(1 => -110.0, 2 => 45.0))
		for (t, total) in ((1, 80 + 30 - 110), (2, -20 - 10 - 15 + 45)) # the balancing transactions net to zero in each MTU
			@test total == 0
		end
		out = B.WindResponseMetrics(net, Dict(1 => -100.0, 2 => 50.0))
		trading = ["Storage", "5G_Peak", "1D_HighBid"]
		# wind-decrease MTUs: agents' nets 80, 30, 0 (total 110); wind-increase MTUs: -20, -10, -15 (total -45)
		@test out["Storage"][B.UP_SHARE] ≈ 100 * 80 / 110 && out["5G_Peak"][B.UP_SHARE] ≈ 100 * 30 / 110 && out["1D_HighBid"][B.UP_SHARE] ≈ 0.0
		@test sum(out[a][B.UP_SHARE] for a in trading) ≈ 100
		@test out["Storage"][B.DOWN_SHARE] ≈ 100 * 20 / 45 && out["5G_Peak"][B.DOWN_SHARE] ≈ 100 * 10 / 45 && out["1D_HighBid"][B.DOWN_SHARE] ≈ 100 * 15 / 45
		@test sum(out[a][B.DOWN_SHARE] for a in trading) ≈ 100
		@test ismissing(out[B.SPILL_AGENT][B.UP_SHARE]) && ismissing(out[B.SPILL_AGENT][B.DOWN_SHARE]) # spillage is not a trade
		@test !haskey(out, "6G_Wind") # wind is the reference, not a trading agent
		# the MWh nets behind the shares (injection-positive in both segments)
		@test out["Storage"][B.RESPONSE_TO_FALL] ≈ 80 && out["5G_Peak"][B.RESPONSE_TO_FALL] ≈ 30 && out["1D_HighBid"][B.RESPONSE_TO_FALL] ≈ 0 && out[B.SPILL_AGENT][B.RESPONSE_TO_FALL] ≈ -10
		@test out["Storage"][B.RESPONSE_TO_RISE] ≈ -20 && out["5G_Peak"][B.RESPONSE_TO_RISE] ≈ -10 && out["1D_HighBid"][B.RESPONSE_TO_RISE] ≈ -15 && out[B.SPILL_AGENT][B.RESPONSE_TO_RISE] ≈ -5
		# in each segment the agents plus the spillage add up to minus the wind forecast change
		@test sum(out[a][B.RESPONSE_TO_FALL] for a in [trading; B.SPILL_AGENT]) ≈ -out[B.CAUSE_AGENT][B.RESPONSE_TO_FALL] ≈ 100
		@test sum(out[a][B.RESPONSE_TO_RISE] for a in [trading; B.SPILL_AGENT]) ≈ -out[B.CAUSE_AGENT][B.RESPONSE_TO_RISE] ≈ -50
		# a demand agent that only consumed MORE in a wind-decrease MTU: nothing it did is an up transaction, but its net there is negative
		against = B.WindResponseMetrics(Dict("1D_HighBid" => Dict(1 => 40.0), "Storage" => Dict(1 => 140.0), "6G_Wind" => Dict(1 => -100.0)), Dict(1 => -100.0))
		@test against["1D_HighBid"][B.RESPONSE_TO_FALL] ≈ -40 && against["1D_HighBid"][B.UP_SHARE] ≈ -40
		@test B.TradeQuantities([40.0]; demand=true)[B.UP] == 0.0 # the per-transaction up balancing row stays 0
		cause = out[B.CAUSE_AGENT]
		@test cause[B.NET] ≈ -50 && cause[B.UP] ≈ 100 && cause[B.DOWN] ≈ -50 && cause[B.GROSS] ≈ 150 && ismissing(cause[B.UP_SHARE])
		@test cause[B.RESPONSE_TO_FALL] ≈ -100 && cause[B.RESPONSE_TO_RISE] ≈ 50 # the wind change itself, with its own sign
		spill = out[B.SPILL_AGENT]
		@test spill[B.NET] ≈ -15 && spill[B.UP] ≈ 0 && spill[B.DOWN] ≈ -15 # -(10 + 5) more spillage, both withdrawals
		quiet = B.WindResponseMetrics(Dict("Storage" => Dict(1 => 0.0), "6G_Wind" => Dict(1 => 0.0)), Dict(1 => 0.0))
		@test ismissing(quiet["Storage"][B.UP_SHARE]) && ismissing(quiet["Storage"][B.DOWN_SHARE]) # nothing traded, no shares
	end

	@testset "without a wind forecast change the share rows are missing; with it they are filled in" begin
		@test all(ismissing, [q[m] for q in values(B.BalancingTradeQuantities(tx, 0:10)) for m in B.SHARE_METRICS])
		with_change = B.BalancingTradeQuantities(tx, 0:10; wind_forecast_change=Dict(t => -1.0 for t in 0:10))
		@test B.SPILL_AGENT in keys(with_change) && B.CAUSE_AGENT in keys(with_change)
		@test ismissing(with_change["6G_Wind"][B.UP_SHARE]) # wind has no share
		@test all(ismissing, [with_change["6G_Wind"][m] for m in B.NEED_METRICS]) && !ismissing(with_change["Storage"][B.RESPONSE_TO_FALL])
	end

@testset "float noise is reported as zero" begin
		@test B.TradeQuantities([1.5, -1.5 + 1e-13])[B.NET] == 0.0
	end

	@testset "runs without a Segment column are rejected" begin
		@test_throws String B.BalancingTradeQuantities(select(tx, Not(:Segment)), 0:10)
	end

	@testset "table layout: adjacent-pair or subject-relative MWh differences" begin
		q = B.BalancingTradeQuantities(tx, 0:10; agents=["4G_Shoulder", "3G_Base"])
		by_case = Dict("A" => q, "B" => q, "C" => q)
		adjacent = B.BuildTable(by_case, ["A", "B", "C"]; agents=["4G_Shoulder", "3G_Base"])
		@test nrow(adjacent) == 2 * length(B.TABLE_METRICS)
		@test names(adjacent)[end-1:end] == ["B vs A (MWh)", "C vs B (MWh)"]
		subject = B.BuildTable(by_case, ["A", "B", "C"]; agents=["4G_Shoulder", "3G_Base"], compare_to_subject=true)
		@test names(subject)[end-1:end] == ["C vs A (MWh)", "C vs B (MWh)"]
		scaled = Dict(agent => Dict(m => 2v for (m, v) in metrics) for (agent, metrics) in q)
		diffs = B.BuildTable(Dict("A" => q, "B" => scaled), ["A", "B"]; agents=["4G_Shoulder", "3G_Base"])
		@test isequal(diffs[!, "B vs A (MWh)"], diffs.B .- diffs.A) # MWh differences, not percentages (missing where a share is missing)
	end

	@testset "the LaTeX table shows net, up, down and the shares for every agent but the locked generators" begin
		by_case = Dict("A" => B.BalancingTradeQuantities(tx, 0:10), "B" => B.BalancingTradeQuantities(tx, 0:10))
		tex = B.TexTable(B.BuildTable(by_case, ["A", "B"]))
		@test !any(in(["Base", "Shoulder", "Solar"]), tex.Agent)
		@test Set(tex.Metric) == Set(["Net energy traded (MWh)", "Up balancing (MWh)", "Down balancing (MWh)", B.UP_SHARE, B.DOWN_SHARE])
		@test all(a -> count(==(a), tex.Agent) == 5, unique(tex.Agent)) # every shown agent has all five rows
		@test B.FormatThousands(1234567.8) == "1,234,568" && B.FormatThousands(-1349.4) == "-1,349" && B.FormatShare(12.345) == "12.3" && B.FormatShare(-0.01) == "0.0"
		@test sort(unique(tex.Agent)) == sort(["High Bid", "Moderate Bid", "Peak", "Wind", "Storage"])
	end

	@testset "PerformAnalysis writes the table" begin
		mktempdir() do dir
			case_path = joinpath(dir, "case")
			mkpath(case_path)
			XLSX.writetable(joinpath(case_path, "transactions.xlsx"), "data" => tx)
			df = B.PerformAnalysis(Dict("Case A" => case_path, "Case B" => case_path); cases=["Case A", "Case B"], output_base=joinpath(dir, "out"), time_range=0:10)
			@test isfile(joinpath(dir, "out", "balancing_trade_quantities", "balancing_trade_quantities.xlsx"))
			@test "Case B vs Case A (MWh)" in names(df)
			# the workbook has the segment table and the interpretation only (no per-transaction trades sheet)
			sheets = XLSX.sheetnames(XLSX.readxlsx(joinpath(dir, "out", "balancing_trade_quantities", "balancing_trade_quantities.xlsx")))
			@test sheets == ["up-down segments", "interpretation"]
			interpretation = XLSX.readtable(joinpath(dir, "out", "balancing_trade_quantities", "balancing_trade_quantities.xlsx"), "interpretation")
			text = lowercase(join(vcat(string.(interpretation.data[1]), string.(interpretation.data[2])), " "))
			@test !occursin("response", text) && !occursin("cause", text)
		end
	end
end

if !isdefined(Main, :PostAnalysisSpillage)
	include("../src/lib/post_analysis/analyses/post_analysis_spillage.jl")
end

@testset "Wind and solar spillage of the balancing dispatch" begin
	W = PostAnalysisSpillage
	# mtu 0..3; available wind 10, dispatched 6, 10, 4, 10 => spilled 4, 0, 6, 0; solar available 5, dispatched
	# 5, 1, 5, 5 => spilled 0, 4, 0, 0; one non-balancing row is ignored
	dd = DataFrame(mtu=[0, 1, 2, 3, 3], Segment=["Balancing", "Balancing", "Balancing", "Balancing", "Energy"],
		Q_6G_Wind=[10.0, 10.0, 10.0, 10.0, 99.0], var"6G_Wind"=[6.0, 10.0, 4.0, 10.0, 0.0],
		Q_7G_Solar=[5.0, 5.0, 5.0, 5.0, 99.0], var"7G_Solar"=[5.0, 1.0, 5.0, 5.0, 0.0])

	@testset "spillage is read from the balancing rows in the time range" begin
		all_mtus = W.Spillage(dd, 0:3)
		@test all_mtus["Wind Available (MWh)"] ≈ 40.0
		@test all_mtus["Wind Spillage (MWh)"] ≈ 10.0
		@test all_mtus["Wind Spillage (% of available)"] ≈ 25.0
		@test all_mtus["Solar Available (MWh)"] ≈ 20.0
		@test all_mtus["Solar Spillage (MWh)"] ≈ 4.0
		@test all_mtus["Solar Spillage (% of available)"] ≈ 20.0
		@test W.Spillage(dd, 0:1)["Wind Spillage (MWh)"] ≈ 4.0
	end

	@testset "runs without a Segment column or without wind or solar are rejected" begin
		@test_throws String W.Spillage(select(dd, Not(:Segment)), 0:3)
		@test_throws String W.Spillage(select(dd, Not(:Q_6G_Wind)), 0:3)
		@test_throws String W.Spillage(select(dd, Not(:Q_7G_Solar)), 0:3)
	end

	@testset "PerformAnalysis writes the totals, daily and interpretation sheets" begin
		mktempdir() do dir
			for case in ("A", "B")
				mkpath(joinpath(dir, case))
				XLSX.writetable(joinpath(dir, case, "final_dispatch_decisions.xlsx"), "data" => dd)
			end
			paths = Dict("A" => joinpath(dir, "A"), "B" => joinpath(dir, "B"))
			totals = W.PerformAnalysis(paths; cases=["A", "B"], output_base=joinpath(dir, "out"), time_range=0:3)
			@test "B vs A" in names(totals)
			@test totals[totals.Indicator .== "Solar Spillage (MWh)", "A"] == [4.0]
			file = joinpath(dir, "out", "spillage", "spillage.xlsx")
			@test XLSX.sheetnames(XLSX.readxlsx(file)) == ["totals", "interpretation"]
			@test isfile(joinpath(dir, "out", "spillage", "spillage.tex"))
		end
	end
end

if !isdefined(Main, :PostAnalysisWindowLengthBalancingEnergy)
	include("../src/lib/post_analysis/analyses/post_analysis_window_length_balancing_energy.jl")
end

@testset "Window length balancing energy table" begin
	W = PostAnalysisWindowLengthBalancingEnergy
	values = Dict("36h" => 10.0, "48h" => 13.0, "72h" => 12.0)
	table = W.BuildTable(["36h", "48h", "72h"], ["X"], W.SEGMENTS, (case, item, segment) -> segment == "Balancing" ? missing : values[case]; item_label="Item")
	@test names(table) == ["Item", "Segment", "36h", "48h", "72h", "48h vs 36h (difference)", "72h vs 48h (difference)"]
	@test table.Segment == ["Total", "Energy", "Balancing"]
	@test table[1, "48h vs 36h (difference)"] == 3.0 # compared minus base, not a percentage
	@test table[1, "72h vs 48h (difference)"] == -1.0
	@test ismissing(table[3, "48h vs 36h (difference)"]) # undefined where a value is missing
end
