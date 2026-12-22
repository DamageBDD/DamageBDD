-module(ecai_robotics_lessons).
-export([all/0,lesson/1,prompt/1]).
all()->[
 {traffic,"Traffic lights","Sequence three colours; predict the next colour.",[{led,red},{wait,500},{led,yellow},{wait,500},{led,green}]},
 {pulse,"Motor pulse","Predict which wheel moves; observe with wheels off the ground.",[{motor,1,1,1,500}]},
 {reverse,"Reversing","Compare the direction of two equal pulses.",[{motor,1,1,1,500},{motor,1,2,1,500}]},
 {speed,"Speed comparison","Measure rotations at two speed settings; do not assume linearity.",[{motor,1,1,1,500},{motor,1,1,2,500}]},
 {timing,"Time comparison","Compare rotations for half a second and one second.",[{motor,1,1,1,500},{motor,1,1,1,1000}]},
 {wheels,"Wheel mapping","Identify each wheel and its direction with the chassis supported.",[{motor,1,1,1,500},{motor,2,1,1,500}]},
 {gears,"Gear ratio","Change gearing with power off; count rotations before and after.",[{motor,1,1,1,500}]},
 {friction,"Friction","Compare free wheel rotation with hand-turned wheels on different surfaces while powered off.",[stop]},
 {signals,"Signal code","Invent a colour code, predict it, then compare the observed sequence.",[{led,blue},{wait,500},{led,red},{wait,500},{led,off}]},
 {repeat,"Repeatability","Repeat an identical pulse and compare manually measured rotations.",[{motor,2,1,1,500},{wait,500},{motor,2,1,1,500}]}].
lesson(Id)->case lists:keyfind(Id,1,all()) of false->{error,unknown_lesson}; L->{ok,L} end.
%% Only curated content; no child's notes or commands leave the workstation.
prompt(Id)->case lesson(Id) of {ok,{_,Title,Question,_}}->
    {ok,iolist_to_binary(["Explain this robotics concept to a 9-year-old. Never issue device commands. ",Title,": ",Question])}; E->E end.
