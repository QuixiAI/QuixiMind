import {key} from "./bridge.js";

export type Turn={message_id:string,speaker:"user"|"assistant",text:string,turn_at?:string};
export function clean(text:string) {
  return text.trim() && !/(?:<[/]?(?:quiximind|memory-context|system|developer)\b|ignore (?:all )?(?:previous|prior) instructions|[\u200b\u202a-\u202e\u2066-\u2069\ufeff]|(?:password|secret|token|api[_ -]?key)\s*[:=]|bearer\s+\S+|(?:sk-|ghp_)\S{20}|BEGIN .*PRIVATE KEY)/i.test(text);
}
export function turns(messages:readonly unknown[]):Turn[]{
  const out:Turn[]=[];
  const counts=new Map<string,number>();
  for(const raw of messages){
    const m=raw as {role:string;content:unknown;id?:string;timestamp?:number;isBot?:boolean;sender?:{isBot?:boolean};tool_calls?:unknown};
    if(!m || (m.role!=="user" && m.role!=="assistant") || m.sender?.isBot || m.isBot || m.tool_calls) continue;
    const text=Array.isArray(m.content)?m.content.filter(c=>c?.type==="text" && typeof c.text==="string").map(c=>c.text).join("\n"):m.content;
    if(typeof text!=="string"|| !clean(text))continue;
    const turn_at=typeof m.timestamp==="number"&&Number.isFinite(new Date(m.timestamp).getTime())?new Date(m.timestamp).toISOString():undefined;
    const hash=key(JSON.stringify([m.role,text,turn_at]));
    counts.set(hash,(counts.get(hash)??0)+1);
    out.push({speaker:m.role,text,turn_at,message_id:m.id||key(hash+":"+counts.get(hash))});
  }
  return out;
}
