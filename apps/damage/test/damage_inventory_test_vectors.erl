%% Independent offline reference fixtures; private scalars 1 and 2 are PUBLIC TEST KEYS.
-module(damage_inventory_test_vectors).
-export([get/0]).
get() -> #{
    description => <<"Offline generated vectors using public test private scalars 1 and 2; not live wallet keys">>,
    pubkey => <<"0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798">>,
    pubkey2 => <<"02c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5">>,
    nip44_conversation_key => <<"c41c775356fd92eadc63ff5a0dc1da211b268cbea22316767095b2871ea1412d">>,
    nip44_payload => <<"AgABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4fWQK8CIyt/lRCpdV9KkpMl6srCLdeiHRyfCL4ypzkTGqhKTN2uydyAlhagof/oeEcMvOIOZFq+EyouABoQV0Jbd21">>,
    bolt11 => <<"lnbc20u1pj48ugqpp5ve584t0cv27hwmy0cx9ca8uwyqyfw9y9dm3r8vus9fv36r2l9yjssp5qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqsdp0feshg6tkv5sxjmnkv4h8gmmj0ysx7enxd35kuefqw3jhxaqnp4qfumuen7l8wthtz45p3ftn58pvrs9xlumvkuu2xet8egzkcklqtesj8560sdxhw6v7zchhe3cqsec96pfdv5geuspkxykvmytjgnsesetx97xc0dn3xdx9g8r8x3qfky28l2lwzw4y09p2yupw9htfn2eazsq6mc3ww">>,
    payment_hash => <<"66687aadf862bd776c8fc18b8e9f8e20089714856ee233b3902a591d0d5f2925">>
}.
