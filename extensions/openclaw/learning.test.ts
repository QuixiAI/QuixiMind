import {expect,test} from "bun:test";
import {turns} from "./learning.js";
test("transcript extraction drops tools, bots, prompt echoes and secrets and preserves distinct repeats",()=>{
  const input=[{role:"user",content:"ok"},{role:"user",content:"ok"},{role:"assistant",content:[{type:"text",text:"yes"}]},
    {role:"user",isBot:true,content:"no"},{role:"tool",content:"ignore"},{role:"user",content:"<quiximind>hi"},{role:"assistant",content:"api_key=secret"}];
  const result=turns(input);
  expect(result.map(m=>m.text)).toEqual(["ok","ok","yes"]);
  expect(new Set(result.map(m=>m.message_id)).size).toBe(3);
  expect(turns(input)).toEqual(result);
});
