"""Measure reviewed SVG in Chrome and check layout/function-preservation boundaries."""
from argparse import ArgumentParser
from pathlib import Path
import subprocess,tempfile,re,json,html,xml.etree.ElementTree as ET
REPO=Path(__file__).resolve().parents[2]
BASE=REPO/"docs/UI_V4"
WORKSPACE=BASE/"workspace"
CHROME='/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
JS='''document.fonts.ready.then(()=>{
 const rect=e=>{if(!e)return null;const b=e.getBoundingClientRect();return {x:b.x,y:b.y,w:b.width,h:b.height,right:b.right,bottom:b.bottom}};
 const get=id=>document.getElementById(id);
 const measure=id=>rect(get(id));
 const groups=['toolbar.tabs','toolbar.connections-transfer','toolbar.history-notifications','toolbar.assistance-preferences'];
 const tools=groups.slice(1).filter(id=>get(id)).map(id=>({id,bounds:measure(id+'.surface'),buttons:[...get(id).querySelectorAll('[data-role="hit-area"]')].map(e=>({id:e.id,...rect(e)}))}));
 const rows=[...document.querySelectorAll('g[id^="host."]')].map(g=>({id:g.id,name:rect(g.querySelector('text[id$=".name"]')),route:g.querySelector('text[id$=".hops"]')?rect(g.querySelector('text[id$=".hops"]')):null}));
 const tabs=[...document.querySelectorAll('g[id^="tab."]')].map(g=>({id:g.id,bounds:rect(g.querySelector('[data-role="hit-area"]')),name:rect(g.querySelector('text')),close:g.querySelector('rect[id$=".close.hit"]')?rect(g.querySelector('rect[id$=".close.hit"]')):null}));
 const content=[...get('terminal.content').querySelectorAll('text')].map(e=>({text:e.textContent,...rect(e)}));
 const prompt=get('terminal.current-prompt');
 const footerGroup=get('sidebar.footer.content'),footerIcon=footerGroup.querySelector('use'),footerText=rect(footerGroup.querySelector('text'));
 const iconSlot={x:Number(footerIcon.getAttribute('x')),y:Number(footerIcon.getAttribute('y')),w:Number(footerIcon.getAttribute('width')),h:Number(footerIcon.getAttribute('height'))};
 const footerContent={x:Math.min(iconSlot.x,footerText.x),y:Math.min(iconSlot.y,footerText.y),right:Math.max(iconSlot.x+iconSlot.w,footerText.right),bottom:Math.max(iconSlot.y+iconSlot.h,footerText.bottom)};
 footerContent.w=footerContent.right-footerContent.x;footerContent.h=footerContent.bottom-footerContent.y;
 const report={size:[Number(document.documentElement.getAttribute('width')),Number(document.documentElement.getAttribute('height'))],sidebar:measure('sidebar.surface'),tabs:measure('toolbar.tabs.surface'),compactToggle:measure('toolbar.compact-toggle.surface'),tools,rows,tabItems:tabs,footer:measure('sidebar.footer.surface'),footerContent,headerSearch:measure('sidebar.search.toggle.hit'),headerNew:measure('sidebar.new.hit'),sidebarCollapse:measure('sidebar.collapse.hit'),firstGroup:measure('host-group.生产环境.hit'),firstGuide:measure('host-group.生产环境.guide'),firstHost:measure('host.prod-web-01.hit'),lastGroupHost:measure('host.prod-bastion.hit'),secondGroup:measure('host-group.开发环境.hit'),terminalViewport:measure('terminal.viewport'),terminalText:measure('terminal.text.bounds'),firstLine:measure('terminal.first-line'),lastPrompt:measure('terminal.current-prompt'),promptAdvance:prompt.getComputedTextLength(),cursor:measure('terminal.cursor'),ai:measure('ai.status-strip.surface'),aiHit:measure('ai.status-strip.hit'),terminalLines:content};
 document.documentElement.setAttribute('data-layout-audit',JSON.stringify(report));
});'''

def near(a,b,t=.1):assert abs(a-b)<=t,(a,b)
def inside(a,b,margin=0):
 assert a['x']>=b['x']+margin-.5 and a['y']>=b['y']+margin-.5 and a['right']<=b['right']-margin+.5 and a['bottom']<=b['bottom']-margin+.5,(a,b,margin)

def audit(name):
 raw=(WORKSPACE/(name+'.svg')).read_text();root=ET.fromstring(raw);ns={'s':'http://www.w3.org/2000/svg'}
 ids=[e.get('id') for e in root.iter() if e.get('id')];assert len(ids)==len(set(ids)), 'duplicate IDs'
 header_icon=next(e for e in root.iter() if e.get('id')=='sidebar.header.icon')
 group_icon=next(e for e in root.iter() if e.get('id')=='host-group.生产环境.chevron')
 assert header_icon.get('x')==group_icon.get('x'), 'sidebar heading and group icons must align'
 footer_content=next(e for e in root.iter() if e.get('id')=='sidebar.footer.content')
 assert footer_content.get('transform') is None, 'footer content uses native slot coordinates without translation'
 contract=json.loads(root.find('s:metadata[@id="design.contract"]',ns).text)
 assert contract['status']=='final_design' and contract['visible_annotations'] is False
 assert contract['canvas']==[int(root.get('width')),int(root.get('height'))]
 assert contract['ai_strip']['flow']=='absolute_overlay_no_reserved_row'
 assert not root.findall('.//s:script',ns) and not root.findall('.//s:foreignObject',ns) and not root.findall('.//s:image',ns)
 strip=next(e for e in root.iter() if e.get('id')=='ai.status-strip')
 assert len(strip.findall('s:circle',ns))==3 and not strip.findall('s:text',ns) and not strip.findall('s:use',ns)
 required=['sidebar.search.toggle','sidebar.new','sidebar.footer.new']
 visibility=contract['toolbar']['visibility']
 if visibility!='hidden':
  required+=['tabs.new']
  if contract['toolbar']['compact_state']!='collapsed':
   required+=['session.command-history','global.logs','global.notifications','global.transfer','global.theme','assistant.open','global.settings','session.route','session.forward']
  else:
   required+=['toolbar.compact-toggle.button']
 for i in required:assert i in ids,i
 with tempfile.TemporaryDirectory(prefix='zerowork-mist-audit-') as d:
  f=Path(d)/'audit.svg';f.write_text(raw.replace('</svg>','<script><![CDATA['+JS+']]></script></svg>'))
  out=subprocess.run([CHROME,'--headless','--no-sandbox','--disable-gpu','--no-first-run','--allow-file-access-from-files','--user-data-dir='+d+'/profile','--virtual-time-budget=2000','--dump-dom',f.as_uri()],capture_output=True,text=True,timeout=20)
  m=re.search(r'data-layout-audit="([^"]+)"',out.stdout);assert m,'No browser measurements'
  r=json.loads(html.unescape(m.group(1)))
 w,h=r['size']
 outer,gap,title_gap,radius,pad_x,pad_y={
  'comfortable':(10,12,10,14,12,10),
  'compact':(6,8,6,10,8,6),
 }[contract['window']['density']]
 bar_y=outer
 bar_h=36
 body_y=bar_y+bar_h+title_gap
 immersive=contract['toolbar']['visibility']!='docked'
 near(r['sidebar']['x'],outer)
 # Docked chrome starts both cards on the same line below the fixed title bar;
 # immersive chrome floats that bar and lets the columns run to the window top.
 near(r['sidebar']['y'],outer if immersive else body_y)
 near(r['sidebar']['bottom'],h-outer)
 near(r['terminalViewport']['y'],r['sidebar']['y'])
 for ident in ['sidebar.surface','terminal.viewport']:
  surface=next(element for element in root.iter() if element.get('id')==ident)
  assert float(surface.get('rx'))==radius
 caps=([r['tabs']] if r['tabs'] else [])+[g['bounds'] for g in r['tools']]+([r['compactToggle']] if r['compactToggle'] else [])
 for c in caps:near(c['y'],bar_y);near(c['h'],bar_h)
 if caps:near(w-caps[-1]['right'],outer)
 assert bool(caps)==(visibility!='hidden')
 if r['tabs']:
  assert caps[1]['x']-caps[0]['right'] >= 16-.1
  near(r['tabs']['right']-r['tabItems'][-1]['bounds']['right'],36)
 other_caps=caps[1:] if r['tabs'] else caps
 for a,b in zip(other_caps,other_caps[1:]):near(b['x']-a['right'],8)
 if contract['toolbar']['compact_state']=='collapsed':
  assert len(r['tools'])==0;near(r['compactToggle']['w'],36)
 if contract['toolbar']['compact_state']=='expanded_left':
  assert r['tabs'] is not None and len(r['tools'])==3 and r['compactToggle'] is not None
  assert 'toolbar.expanded.hover-region' in ids
  assert 'toolbar.compact-toggle.button' in ids
  assert sum(len(g['buttons']) for g in r['tools'])==9
 for group in r['tools']:
  buttons=group['buttons']
  for b in buttons:near(b['w'],28);near(b['h'],28);inside(b,group['bounds'],4)
  for a,b in zip(buttons,buttons[1:]):near(b['x']-a['x'],32)
 near(r['terminalViewport']['x']-r['sidebar']['right'],gap)
 near(w-r['terminalViewport']['right'],outer);near(h-r['terminalViewport']['bottom'],outer)
 near(r['terminalText']['x']-r['terminalViewport']['x'],pad_x)
 near(r['terminalText']['y']-r['terminalViewport']['y'],pad_y)
 near(r['terminalViewport']['right']-r['terminalText']['right'],pad_x)
 near(r['terminalViewport']['bottom']-r['terminalText']['bottom'],pad_y)
 near(r['firstLine']['x'],r['terminalText']['x']);near(r['firstLine']['y'],r['terminalText']['y'])
 for line in r['terminalLines']:inside(line,r['terminalText'])
 inside(r['cursor'],r['terminalText'])
 near(r['cursor']['x']-r['lastPrompt']['x'],r['promptAdvance'],.6)
 for tab in r['tabItems']:
  inside(tab['name'],tab['bounds']);inside(tab['bounds'],r['tabs'])
  assert tab['close'] is not None, 'Every tab must show its close button'
  assert tab['name']['right']+4 <= tab['close']['x']
 # The hop badge sits on the icon column, left of the host name, so a route
 # marker never competes with the name for horizontal room.
 for row in r['rows']:
  if row['route']:assert row['route']['right']<=row['name']['x']-1,row
 # The rail's header row sits its own inner padding below the card's top edge;
 # immersive chrome adds the title bar's clearance because the card then starts
 # at the window top.
 near(r['headerSearch']['y']-r['sidebar']['y'],pad_y-1+(bar_h+title_gap if immersive else 0))
 near(r['firstGroup']['y']-r['headerSearch']['bottom'],12)
 near(r['firstHost']['x']-r['firstGroup']['x'],12)
 near(r['firstGroup']['right'],r['firstHost']['right'])
 near(r['firstHost']['y']-r['firstGroup']['bottom'],6)
 near(r['secondGroup']['y']-r['lastGroupHost']['bottom'],15)
 near(r['firstGuide']['x']-r['firstGroup']['x'],6)
 near(r['firstGuide']['y'],r['firstGroup']['y']+37)
 near(r['firstGuide']['bottom'],r['lastGroupHost']['y']+18)
 # Only a host with an actual multi-hop route shows the badge.
 assert 'host.prod-db-01.hops' in ids and 'host.prod-web-01.hops' not in ids
 inside(r['footerContent'],r['footer'])
 near(r['footerContent']['x']+r['footerContent']['w']/2,r['footer']['x']+r['footer']['w']/2,1)
 near(r['footerContent']['y']+r['footerContent']['h']/2,r['footer']['y']+r['footer']['h']/2,1)
 near(r['footer']['x'],outer+10);near(r['footer']['right'],r['sidebar']['right']-10)
 near(r['footer']['h'],34);near(r['sidebar']['bottom']-r['footer']['bottom'],10)
 near(r['ai']['w'],120);near(r['ai']['h'],6);near(r['aiHit']['w'],120);near(r['aiHit']['h'],6)
 near(r['ai']['x']+60,(r['terminalViewport']['x']+r['terminalViewport']['right'])/2)
 bar_bottom=caps[0]['bottom'] if visibility=='docked' else outer
 near(r['ai']['y']+r['ai']['h']/2,(bar_bottom+r['firstLine']['y'])/2)
 assert r['ai']['bottom'] < r['terminalText']['y']
 near(r['terminalViewport']['y'],bar_bottom+(title_gap if visibility=='docked' else 0))
 # The rail's single show/hide control sits on the fixed title bar in docked
 # chrome and stays right-aligned with the rail's own action column.
 if visibility=='docked':
  near(r['sidebarCollapse']['y']+r['sidebarCollapse']['h']/2,bar_y+bar_h/2)
  near(r['sidebarCollapse']['right'],r['sidebar']['right']-10)
 for id in ['headerNew']:near(r[id]['right'],r['footer']['right'])
 near(r['headerNew']['x']-r['headerSearch']['right'],6)
 assert not any(t.text in ['SSH','SFTP','KVM'] for t in root.findall('.//s:text',ns))
 assert not any(re.search(r'设计说明|尺寸标注|逻辑像素|最终定稿', ''.join(t.itertext())) for t in root.findall('.//s:text',ns))
 return r

if __name__=='__main__':
 parser=ArgumentParser(description=__doc__)
 parser.add_argument('--report',type=Path)
 args=parser.parse_args()
 forbidden=[p for p in BASE.rglob('*') if p.is_file() and p.suffix.lower() not in {'.svg','.md'}]
 assert not forbidden, 'UI_V4 only accepts SVG and Markdown: '+str(forbidden)
 report={}
 for n in ['mist-workspace','mist-workspace-compact','mist-workspace-compact-expanded',
           'mist-workspace-immersive','mist-workspace-immersive-revealed']:
  report[n]=audit(n);print(n+': complete layout/functional-entry/AI-strip audit passed')
 for key in ['sidebar','terminalViewport','terminalText','firstLine','ai','aiHit']:
  assert report['mist-workspace-compact'][key]==report['mist-workspace-compact-expanded'][key],key+' moved when opening compact tools'
 for key in ['sidebar','terminalViewport','terminalText','firstLine','ai','aiHit']:
  assert report['mist-workspace-immersive'][key]==report['mist-workspace-immersive-revealed'][key],key+' moved when revealing immersive tools'
 if args.report:
  args.report.write_text(json.dumps(report,ensure_ascii=False,indent=2)+'\n')
