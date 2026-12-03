-module(cure_abi).
-export([classify/1]).
-spec classify(term()) -> true | false | unavailable.

classify(Value) when is_integer(Value) ->
    try 'Cure.Domain.Positive':classify(Value) of
        positive -> true;
        nonpositive -> false;
        _ -> unavailable
    catch
        error:_ -> unavailable
    end;
classify(_) -> unavailable.
