"""Generate the final editable UI SVG; specifications never render on the canvas."""
from pathlib import Path
from html import escape
import re, math, json

REPO = Path(__file__).resolve().parents[2]
BASE = REPO / "docs/UI_V4"
WORKSPACE = BASE / "workspace"
# Reuse the reviewed icon/font resources. Strip obsolete clips and replace shadows.
DEFS = (WORKSPACE/'mist-workspace.svg').read_text().split('<defs>',1)[1].split('</defs>',1)[0]
DEFS = re.sub(r'<clipPath.*?</clipPath>', '', DEFS, flags=re.S)
DEFS = re.sub(r'<filter id="(?:raised|sidebar-shadow|mist-raised|mist-sidebar-shadow)".*?</filter>', '', DEFS, flags=re.S)
DEFS = re.sub(r'<symbol id="sidebar-(?:server|route|monitor|plus|search|down|chevron)".*?</symbol>', '', DEFS, flags=re.S)
DEFS = re.sub(r'<linearGradient id="mist-(?:pane|glass|selection)".*?</linearGradient>', '', DEFS, flags=re.S)
# The reviewed file is also this script's input, so a re-run must not stack a
# second copy of every symbol. Keep the first definition of each id.
def _dedupe_defs(markup):
 seen=set()
 def keep(match):
  ident=re.search(r'id="([^"]+)"',match.group(0)).group(1)
  if ident in seen:return ''
  seen.add(ident)
  return match.group(0)
 return re.sub(r'<(symbol|linearGradient|radialGradient|filter|clipPath|pattern)\b[^>]*id="[^"]+"[^>]*>.*?</\1>',keep,markup,flags=re.S)
DEFS = _dedupe_defs(DEFS)
def sidebar_icon(filename, ident, common=False):
 raw=(REPO/'vendor/zenit/src/ui'/('icons_common' if common else 'icons_oss')/(filename+'.svg')).read_text()
 body=re.search(r'<svg\b[^>]*>(.*?)</svg>',raw,flags=re.S).group(1)
 return f'<symbol id="sidebar-{ident}" viewBox="0 0 24 24"><g fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">{body}</g></symbol>'
DEFS += ''.join(sidebar_icon(filename,ident,common) for filename,ident,common in [('server','server',False),('route','route',False),('screen-share','monitor',False),('plus','plus',True),('search','search',False),('chevron_down','down',True),('chevron_right','chevron',True),('panel-left-close','rail-hide',False),('panel-left-open','rail-show',False)])
DEFS += '''<filter id="mist-raised" x="-50%" y="-60%" width="200%" height="240%"><feDropShadow dx="0" dy="3" stdDeviation="4" flood-color="#18181B" flood-opacity=".07"/></filter><filter id="mist-sidebar-shadow" x="-12%" y="-3%" width="130%" height="108%"><feDropShadow dx="1" dy="2" stdDeviation="5" flood-color="#18181B" flood-opacity=".055"/></filter>'''
DEFS += '''<linearGradient id="mist-pane" x2="0" y2="1"><stop stop-color="#FAFAFC"/><stop offset="1" stop-color="#FFFFFF"/></linearGradient><linearGradient id="mist-glass" x2="0" y2="1"><stop stop-color="#FFFFFF" stop-opacity=".98"/><stop offset="1" stop-color="#F2F2F7" stop-opacity=".81"/></linearGradient><linearGradient id="mist-selection" x2="0" y2="1"><stop stop-color="#F6F7FF"/><stop offset=".22" stop-color="#EAEDFD"/><stop offset="1" stop-color="#DFE3FB"/></linearGradient>'''
P = {'app': '#FFFFFF', 'sidebar': '#F6F6F7', 'surface': '#FFFFFF', 'well': '#EFEFEF', 'selected': '#EAEDFD', 'fg': '#18181B', 'fg2': '#5B5B65', 'fg3': '#676771', 'accent': '#4F5ED9', 'accent_ink': '#4352C7', 'ok': '#15B8A6', 'ok_ink': '#146D58', 'warn': '#D98A00'}

class Drawing:
 def add(self,s):self.parts.append(s)
 def group(self,id,extra=''):self.add(f'<g id="{id}" {extra}>')
 def end(self):self.add('</g>')
 def title(self,s):self.add('<title>'+escape(s)+'</title>')
 def rect(self,x,y,w,h,fill,rx=0,id=None,extra=''):
  ident=f' id="{id}"' if id else ''
  self.add(f'<rect{ident} x="{x}" y="{y}" width="{w}" height="{h}" rx="{rx}" fill="{fill}" {extra}/>')
 def text(self,x,y,s,size=13,col=None,weight=400,id=None,extra=''):
  ident=f' id="{id}"' if id else ''
  self.add(f'<text{ident} x="{x}" y="{y}" font-size="{size}" fill="{col or P["fg"]}" font-weight="{weight}" {extra}>{escape(s)}</text>')
 def icon(self,asset,x,y,size=18,col=None,id=None):
  ident=f' id="{id}"' if id else ''
  self.add(f'<use{ident} href="#{asset}" x="{x}" y="{y}" width="{size}" height="{size}" color="{col or P["fg3"]}"/>')
 def dot(self,x,y,r,fill,id=None,extra=''):
  ident=f' id="{id}"' if id else ''
  self.add(f'<circle{ident} cx="{x}" cy="{y}" r="{r}" fill="{fill}" {extra}/>')
 def hit(self,id,x,y,w,h):self.rect(x,y,w,h,'transparent',rx=14 if w==h==28 else 0,id=id,extra='data-role="hit-area"')
 def write(self,name):
  self.add('</svg>')
  path=WORKSPACE/name
  path.write_text('\n'.join(self.parts))
  print(path)


class Screen(Drawing):
 def __init__(self,w,h,compact=False,tools_expanded=False,immersion=None,search=False,terminal_find=False):
  self.w,self.h,self.compact=w,h,compact
  self.tools_expanded=tools_expanded
  self.immersion=immersion
  self.sidebar_search=search
  self.terminal_find=terminal_find
  self.outer,self.gap,self.title_gap,self.radius,self.pad_x,self.pad_y=(6,8,6,10,8,6) if compact else (10,12,10,14,12,10)
  self.sidebar_width=220 if compact else 238
  # The title bar is one fixed window row; every column below it - both rails
  # and the content card - starts on the same line.
  self.bar_y=self.outer
  self.bar_height=36
  self.body_y=self.bar_y+self.bar_height+self.title_gap
  self.work_x=self.outer+self.sidebar_width+self.gap
  # Immersive chrome floats the bar over the content, so the columns run to the
  # window top again and each rail clears the traffic lights with its own padding.
  self.immersive=immersion is not None
  self.work_y=self.outer if self.immersive else self.body_y
  self.rail_y=self.work_y
  self.work_right=w-self.outer
  self.work_bottom=h-self.outer
  self.rail_clearance=(self.bar_height+self.title_gap) if self.immersive else 0
  self.header_y=self.rail_y+self.pad_y-1+self.rail_clearance
  self.list_y=self.header_y+(32 if search else 24)+12
  self.text_x=self.work_x+self.pad_x
  self.text_y=self.work_y+self.pad_y
  self.text_right=self.work_right-self.pad_x
  self.text_bottom=self.work_bottom-self.pad_y
  self.parts=[]
  self.add(f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}" fill="none"><title>ZeroWork 工作区</title><desc>主机分组、活动终端、会话工具与三点 AI 状态浮条。</desc>')
  self.source_contract()
  self.add(f'<defs>{DEFS}<clipPath id="window.clip"><rect width="{w}" height="{h}" rx="18"/></clipPath><clipPath id="sidebar.list.clip"><rect x="22" y="114" width="{self.sidebar_width-20}" height="{h-self.outer-self.list_y-54}"/></clipPath><clipPath id="terminal.text.clip"><rect x="{self.text_x}" y="{self.text_y}" width="{self.text_right-self.text_x}" height="{self.text_bottom-self.text_y}"/></clipPath></defs><g clip-path="url(#window.clip)">')
  self.rect(0,0,w,h,P['app'],id='window.background')
 def note(self,s):
  assert '--' not in s
  self.add('<!-- '+s+' -->')
 def source_contract(self):
  contract={
   'status':'final_design','units':'logical_px','canvas':[self.w,self.h],
   'preview_scale':2,'theme':'reference-light','specification':'mist-design.md','requirements':'../standards/DESIGN_REQUIREMENTS.md','style_guide':'../standards/STYLE_GUIDE.md',
   'native_implementation_changed':True,'visible_annotations':False,
   'window':{'density':'compact' if self.compact else 'comfortable','outer_margin':self.outer,'sidebar_width':self.sidebar_width,'sidebar_to_workspace':self.gap,'card_radius':self.radius,
    'title_bar':'one_fixed_row_across_the_window','body_top':self.body_y,
    'rail_alignment':'rail_card_top_equals_content_card_top_when_docked',
    'rail_toggle':'single_show_hide_control_on_the_title_bar_right_edge'},
   'toolbar':{'top':self.bar_y,'height':self.bar_height,'radius':18,'gap_to_content':self.title_gap,'behavior':'always' if self.immersion is None else 'on_hover','visibility':self.immersion or 'docked','button_hit':[28,28],'icon':[16,16],
    'rail_toggle_states':{'visible_rail':{'icon':'panel-left-close','hint':'隐藏侧栏 ⌘B'},'hidden_rail':{'icon':'panel-left-open','hint':'显示侧栏 ⌘B'}},'rail_toggle_slot':'fixed_above_the_rail_column_in_both_states',
    'icon_feedback':{'idle':'transparent','hover':'theme_hover_circle','pressed':'theme_pressed_circle','click_end':'transparent_until_physical_leave_and_reenter','disabled':'no_feedback','keyboard_focus':'1px_accent_circle_outline_no_persistent_fill'},'button_shape':'circle','button_state_radius':14,'button_center_pitch':32,'group_gap':8,'tab_to_tools_min_gap':16,'empty_tabs':{'capsule':[36,36],'gap':0,'new_button_center':'capsule_center'},'tab_close':'always_visible','tab_width':'fit_actual_tabs_and_new_button_never_stretch',
    'compact_state':('expanded_left' if self.tools_expanded else 'collapsed') if self.compact else 'full',
    'compact_behavior':'default_show_all_tools; compact_width_or_tabs_exceed_available_width_collapses_to_ellipsis; hover_ellipsis_reveals_all_nine_buttons_left_over_220ms_and_retains_ellipsis; shrink_tab_budget_to_reserve_expanded_tools_and_16px_gap; pointer_leaves_whole_function_region_including_group_gaps_returns_to_ellipsis; opening_click_is_not_forwarded_to_new_buttons; terminal_and_ai_do_not_move',
    'groups':[['connection_route','port_forwarding','global_transfers'],['command_history','session_logs','notifications'],['global_theme','ai_entry','settings']]},
   'terminal':{'viewport':[self.work_x,self.work_y,self.work_right-self.work_x,self.work_bottom-self.work_y],
    'text_bounds':[self.text_x,self.text_y,self.text_right-self.text_x,self.text_bottom-self.text_y],
    'padding':[self.pad_y,self.pad_x,self.pad_y,self.pad_x],'first_visible_glyph_top':self.text_y,
    'scroll':'existing_terminal_document','font_preferences':'preserve_existing_user_settings'},
   'ai_strip':{'visual_and_trigger':[120,6],'dot_diameter':3,'dot_gap':4,
    'center_x':(self.work_x+self.work_right)/2,'center_y':self.ai_center_y,
    'placement':'center_between_visible_toolbar_bottom_and_first_terminal_glyph_top',
    'flow':'absolute_overlay_no_reserved_row','material':'existing_transparent_glass',
    'behavior':'preserve_existing_hover_preview_click_and_state_controller'},
   'sidebar':{'protocol_text_tags':False,'header_actions_right_inset':10,
    'header_to_list_gap':12,'group_gap':15,'member_indent':12,'member_top_gap':6,
    'host_row_height':36,'host_row_pitch':37,'footer_height':34,'footer_radius':10,'search_height':32,'search_radius':16,
    'route_badge':'always_visible_count_in_icon_corner',
    'operations':'preserve_existing_search_creation_grouping_and_connection_actions'},
   'fonts':{'interface':'system-ui / PingFang SC','terminal':'embedded JetBrains Mono Regular'},
  }
  self.note('设计契约仅存于源码 metadata 与注释，不渲染到产品画布。完整规范见 mist-design.md。')
  self.add('<metadata id="design.contract">'+escape(json.dumps(contract,ensure_ascii=False,indent=2),quote=False)+'</metadata>')
 @property
 def ai_center_y(self):
  bar_bottom=self.outer if self.immersion else self.outer+36
  return (bar_bottom+self.text_y)/2
 def capsule(self,id,x,w):
  self.group(id)
  self.rect(x,12,w,36,'url(#mist-glass)',18,id=id+'.surface',extra='filter="url(#mist-raised)" stroke="#FFFFFF" stroke-opacity=".85" stroke-width=".75"')
 def button(self,id,x,asset,label,active=False,badge=False):
  self.group(id);self.title(label);self.hit(id+'.hit',x,16,28,28)
  self.icon(asset,x+6,22,16,P['accent_ink'] if active else P['fg3'],id=id+'.icon')
  if badge:self.dot(x+22,20,2.5,P['accent'],id=id+'.badge')
  self.end()
 def transfer(self,x):
  self.group('global.transfer');self.title('打开全局传输列表 · 68%')
  self.hit('global.transfer.hit',x,16,28,28);cx=x+14;r=11;c=2*math.pi*r
  self.dot(cx,30,r,'none',id='global.transfer.track',extra='stroke="#E4E4E7" stroke-width="2"')
  self.dot(cx,30,r,'none',id='global.transfer.ring',extra=f'stroke="{P["accent"]}" stroke-width="2" stroke-linecap="round" stroke-dasharray="{c*.68} {c}" transform="rotate(-90 {cx} 30)"')
  self.text(cx,33,'68%',8,P['accent_ink'],550,extra='text-anchor="middle"')
  self.end()
 def sidebar(self):
  sw=self.sidebar_width
  offset=self.outer-12
  card_y=self.rail_y
  card_h=self.h-self.outer-card_y
  inner_left=self.outer+10
  inner_right=self.outer+sw-10
  self.group('workspace.sidebar')
  self.rect(self.outer,card_y,sw,card_h,P['sidebar'],self.radius,id='sidebar.surface',extra='filter="url(#mist-sidebar-shadow)" stroke="#FFFFFF" stroke-width=".75"')
  # The title bar is one fixed window row above both rails; the rail's single
  # show/hide control lives on it, not inside the card.
  if not self.immersive:
   self.group('window.native-controls')
   for x,col in [(40,'#FF5F57'),(60,'#FEBC2E'),(80,'#28C840')]:self.dot(x,self.bar_y+18,6,col)
   self.end()
   self.group('workspace.titlebar.rail')
   self.group('sidebar.collapse')
   self.title('隐藏侧栏 ⌘B')
   toggle_x=inner_right-24
   self.hit('sidebar.collapse.hit',toggle_x,self.bar_y+6,24,24)
   self.icon('sidebar-rail-hide',toggle_x+4,self.bar_y+10,16,P['fg2'],id='sidebar.collapse.icon')
   self.end();self.end()
  # Immersive chrome hides the fixed title bar, so the card runs to the window
  # top and has to clear the traffic lights with its own padding.
  header_top=card_y+self.pad_y-1+self.rail_clearance
  header_h=28
  self.group('sidebar.header',extra=f'transform="translate({offset} {header_top-78})"')
  center_adjust=4 if self.sidebar_search else 0
  self.icon('sidebar-server',22,81.5+center_adjust,17,P['accent'],id='sidebar.header.icon')
  if self.sidebar_search:
   self.rect(45,78,sw-73,32,'url(#mist-glass)',16,id='sidebar.search.well',extra='stroke="#D6D7E1" stroke-width=".75"')
   self.text(53,97,'搜索主机、标签、地址…',11,P['fg2'])
  else:
   self.text(45,95,'主机与连接',13,P['fg'],700)
  for asset,x,label,id in [('sidebar-search',sw-52,'搜索主机','sidebar.search.toggle'),('sidebar-plus',sw-22,'新建主机或分组','sidebar.new')]:
   self.group(id);self.title(label);self.hit(id+'.hit',x,78+center_adjust,24,24);self.icon(asset,x+4,82+center_adjust,16,P['fg2']);self.end()
  self.end()
  self.group('sidebar.hosts',extra=f'transform="translate({offset} {self.list_y-114})" clip-path="url(#sidebar.list.clip)"')
  def group_heading(top,name,count,col,collapsed=False):
   self.group('host-group.'+name)
   self.hit('host-group.'+name+'.hit',22,top,sw-20,28)
   self.icon('sidebar-chevron' if collapsed else 'sidebar-down',22,top+8,12,P['fg2'],id='host-group.'+name+'.chevron')
   self.dot(42.5,top+14,2.5,col)
   self.text(51,top+18,name,11.5,P['fg2'],600)
   self.text(sw-3,top+18,str(count),10,P['fg2'],id='host-group.'+name+'.count',extra='text-anchor="end"')
   if not collapsed and count:
    self.add(f'<path id="host-group.{escape(name)}.guide" d="M28 {top+37} V{top+52+(count-1)*37}" stroke="#D9D9DD" stroke-width="1" stroke-linecap="round"/>')
   self.end()
  def host(top,name,proto='SSH',hops='',os='ubuntu',selected=False,online=False):
   ident='host.'+name;self.group(ident)
   rim='stroke="#FFFFFF" stroke-opacity=".73" stroke-width=".75"' if selected else ''
   self.rect(34,top,sw-32,36,'url(#mist-selection)' if selected else 'transparent',10,id=ident+'.hit',extra=f'data-role="hit-area" {rim}')
   self.icon('os-'+os if proto=='SSH' else ('folder' if proto=='SFTP' else 'sidebar-monitor'),43,top+9,18)
   if online:self.dot(61,top+9,3,P['ok'],extra='stroke="#F6F6F7" stroke-width="1.2"')
   self.text(70,top+23,name,12,P['fg'],600 if selected else 500,id=ident+'.name')
   if hops and hops!='0':
    self.text(63,top+7,hops,8.5,P['fg2'],600,id=ident+'.hops',extra='text-anchor="middle" style="font-family:Menlo,monospace"')
   self.end()
  group_heading(114,'生产环境',4,'#8C7CC5')
  host(148,'prod-web-01',selected=True,online=True);host(185,'prod-web-02');host(222,'prod-db-01',hops='1',os='debian');host(259,'prod-bastion',os='debian')
  group_heading(310,'开发环境',3,'#75A99A')
  host(344,'dev-api-01',os='fedora',online=True);host(381,'项目文件','SFTP');host(418,'dev-cache-01',os='debian')
  group_heading(469,'硬件管理',2,'#BEA06B',True)
  self.end()
  if self.compact:self.rect(self.outer+sw+self.gap/2-1,151,2,102,'#C4C4CC',1)
  self.group('sidebar.footer.new');fy=self.h-self.outer-44;mid=self.outer+sw/2
  self.rect(self.outer+10,fy,sw-20,34,'url(#mist-glass)',10,id='sidebar.footer.surface',extra='data-role="hit-area" stroke="#FFFFFF" stroke-width=".75"')
  self.group('sidebar.footer.content')
  self.icon('sidebar-plus',mid-34,fy+10,14,P['fg2']);self.text(mid-14,fy+21,'新建连接',12,P['fg2'],500)
  self.end();self.end();self.end()
 def tab(self,x,w,name,asset,active,color,first=False):
  self.group('tab.'+name)
  fill='url(#mist-selection)' if active else 'transparent'
  if first:
   self.add(f'<path id="tab.{name}.hit" d="M {x+14} 16 H {x+w-7} A 7 7 0 0 1 {x+w} 23 V 37 A 7 7 0 0 1 {x+w-7} 44 H {x+14} A 14 14 0 0 1 {x} 30 A 14 14 0 0 1 {x+14} 16 Z" fill="{fill}" data-role="hit-area"/>')
  else:self.rect(x,16,w,28,fill,7,id='tab.'+name+'.hit',extra='data-role="hit-area"')
  self.rect(x+8,23,2.5,14,color,1.25)
  self.icon(asset,x+19,22,16,P['accent_ink'] if active else P['fg3'])
  if active:self.dot(x+33,22,3.7,P['ok'],extra='stroke="#FFFFFF" stroke-width="1.2"')
  self.text(x+43,34,name,12.5,P['fg'] if active else P['fg3'],550 if active else 400,id='tab.'+name+'.name')
  self.hit('tab.'+name+'.close.hit',x+w-28,20,20,20);self.icon('close',x+w-24,24,12)
  self.end()
 def full_tool_groups(self,conn,hist,pref):
  self.capsule('toolbar.connections-transfer',conn,100)
  self.button('session.route',conn+4,'network','当前会话连接链路')
  self.button('session.forward',conn+36,'plug','当前会话端口转发',True,True)
  self.transfer(conn+68)
  self.end()
  self.capsule('toolbar.history-notifications',hist,100)
  self.button('session.command-history',hist+4,'list-restart','当前终端的命令历史')
  self.button('global.logs',hist+36,'history','回看会话日志')
  self.button('global.notifications',hist+68,'bell','通知',badge=True)
  self.end()
  self.capsule('toolbar.assistance-preferences',pref,100)
  self.button('global.theme',pref+4,'palette','全局主题 · 晴霜')
  self.button('assistant.open',pref+36,'sparkles','AI 助手')
  self.button('global.settings',pref+68,'settings','偏好设置')
  self.end()
 def toolbar(self):
  if self.immersion=='hidden':return
  self.group('workspace.toolbar',extra=f'transform="translate(0 {self.outer-12})"')
  if self.compact:
   toggle=self.w-self.outer-36
   if self.tools_expanded:
    tw=204
    self.capsule('toolbar.tabs',self.work_x,tw)
    self.tab(self.work_x+4,164,'prod-web-01','terminal',True,P['accent'],first=True)
    self.button('tabs.new',self.work_x+tw-32,'plus','新建会话')
    self.end()
    pref=toggle-8-100;hist=pref-8-100;conn=hist-8-100
    self.group('toolbar.expanded.overlay')
    self.hit('toolbar.expanded.hover-region',conn,12,self.w-self.outer-conn,36)
    self.full_tool_groups(conn,hist,pref)
    self.end()
   else:
    tw=204
    self.capsule('toolbar.tabs',self.work_x,tw)
    self.tab(self.work_x+4,164,'prod-web-01','terminal',True,P['accent'],first=True)
    self.button('tabs.new',self.work_x+tw-32,'plus','新建会话')
    self.end()
   self.capsule('toolbar.compact-toggle',toggle,36)
   self.button('toolbar.compact-toggle.button',toggle+4,'more','悬停向左展开全部功能按钮')
   self.end()
  else:
   pref=self.w-self.outer-100;hist=pref-8-100;conn=hist-8-100
   tw=min(732,conn-16-self.work_x)
   self.capsule('toolbar.tabs',self.work_x,tw)
   cur=self.work_x+4
   for i,(width,name,asset,col) in enumerate([(164,'prod-web-01','terminal',P['accent']),(100,'本地','terminal','#98909F'),(128,'项目文件','folder','#5D9F8E'),(144,'BMC 控制台','monitor','#B0925D'),(140,'部署会话组','layers','#A586B6')]):
    self.tab(cur,width,name,asset,i==0,col,first=i==0);cur+=width+4
   self.button('tabs.new',self.work_x+tw-32,'plus','新建会话')
   self.end()
   self.full_tool_groups(conn,hist,pref)
  self.end()
 def ai_strip(self):
  self.group('ai.status-strip',extra='data-owner="active-ai-binding"')
  self.title('打开 AI 助手')
  mid=(self.work_x+self.work_right)/2;x=mid-60;top=self.ai_center_y-3
  # Match the existing strip trigger footprint (120 × 6), not an invented larger trigger.
  self.hit('ai.status-strip.hit',x,top,120,6)
  self.rect(x,top,120,6,'url(#ai-strip-glass)',3,id='ai.status-strip.surface',extra='filter="url(#ai-strip-shadow)" stroke="#FFFFFF" stroke-opacity=".65" stroke-width=".6"')
  col=P['warn'] if self.compact else P['accent']
  for i in range(3):self.dot(mid-7+i*7,top+3,1.5,col,id=f'ai.status-strip.dot.{i}',extra='opacity=".37255"' if i!=1 else '')
  self.end()
 def terminal(self):
  self.group('workspace.terminal')
  self.rect(self.work_x,self.work_y,self.work_right-self.work_x,self.work_bottom-self.work_y,'url(#mist-pane)',self.radius,id='terminal.viewport',extra='data-role="viewport-bounds" filter="url(#mist-raised)" stroke="#E5E5EA" stroke-width=".75"')
  self.rect(self.text_x,self.text_y,self.text_right-self.text_x,self.text_bottom-self.text_y,'transparent',id='terminal.text.bounds',extra='data-role="text-bounds"')
  self.group('terminal.content',extra='clip-path="url(#terminal.text.clip)"')
  first_baseline=self.text_y+13
  def mono(row,s,col=None,id=None):self.text(self.text_x,first_baseline+20*row,s,13,col or P['fg2'],id=id,extra='class="mono"')
  def prompt(row,command='',id=None):
   ident=f' id="{id}"' if id else ''
   self.add(f'<text{ident} x="{self.text_x}" y="{first_baseline+20*row}" font-size="13" class="mono"><tspan fill="{P["ok_ink"]}">admin@prod-web-01</tspan><tspan fill="{P["fg3"]}">:</tspan><tspan fill="{P["accent_ink"]}">/srv/zerowork</tspan><tspan fill="{P["fg"]}">$ {escape(command)}</tspan></text>')
  if self.compact:
   mono(0,'Last login: Fri Nov  6 09:41:22 2026',P['fg3'],id='terminal.first-line')
   prompt(2,'nginx -t')
   mono(4,'nginx: the configuration file')
   mono(5,'/etc/nginx/nginx.conf syntax is ok')
   mono(6,'nginx: configuration test is successful',P['ok_ink'])
   prompt(9,'curl -I https://localhost')
   mono(11,'HTTP/2 200',P['ok_ink']);mono(12,'server: nginx/1.24.0');mono(13,'content-type: text/html')
   prompt(16,id='terminal.current-prompt');cy=first_baseline+20*16
  else:
   mono(0,'Last login: Fri Nov  6 09:41:22 2026 from 10.0.1.8',P['fg3'],id='terminal.first-line')
   prompt(2,'systemctl status nginx --no-pager')
   mono(3,'● nginx.service - A high performance web server',P['fg'])
   mono(4,'     Loaded: loaded (/usr/lib/systemd/system/nginx.service; enabled)')
   self.add(f'<text x="{self.text_x}" y="{first_baseline+100}" class="mono" font-size="13"><tspan fill="{P["fg2"]}">     Active: </tspan><tspan fill="{P["ok_ink"]}">active (running)</tspan><tspan fill="{P["fg2"]}"> since Fri 2026-11-06 09:12:04 CST</tspan></text>')
   for row,s in [(6,'       Docs: man:nginx(8)'),(7,'   Main PID: 1428 (nginx)'),(8,'      Tasks: 5 (limit: 9387)'),(9,'     Memory: 12.4M (peak: 14.8M)'),(10,'        CPU: 1.284s'),(11,'     CGroup: /system.slice/nginx.service'),(12,'             ├─1428 "nginx: master process /usr/sbin/nginx"'),(13,'             ├─1429 "nginx: worker process"'),(14,'             ├─1430 "nginx: worker process"'),(15,'             ├─1431 "nginx: worker process"'),(16,'             └─1432 "nginx: worker process"')]:mono(row,s,P['fg3'] if row>=12 else P['fg2'])
   mono(18,'Nov 06 09:12:04 prod-web-01 systemd[1]: Starting nginx.service...',P['fg3'])
   mono(19,'Nov 06 09:12:04 prod-web-01 systemd[1]: Started nginx.service.',P['fg3'])
   prompt(21,'nginx -t');mono(22,'nginx: the configuration file /etc/nginx/nginx.conf syntax is ok');mono(23,'nginx: configuration file /etc/nginx/nginx.conf test is successful',P['ok_ink'])
   prompt(25,'curl -I https://localhost');mono(26,'HTTP/2 200',P['ok_ink']);mono(27,'server: nginx/1.24.0');mono(28,'content-type: text/html');mono(29,'content-length: 1248')
   prompt(31,'tail -n 3 /var/log/nginx/access.log')
   for row,time in [(32,'10:02:11'),(33,'10:02:21'),(34,'10:02:31')]:mono(row,f'10.0.1.8 - - [06/Nov/2026:{time} +0800] "GET /health HTTP/1.1" 200 2',P['fg3'])
   prompt(37,id='terminal.current-prompt');cy=first_baseline+20*37
  self.rect(self.text_x+257.4,cy-13,7.8,18,P['accent'],1,id='terminal.cursor')
  self.end();self.end()
 def find_bar(self):
  x,y=self.work_right-374,self.work_y+12
  self.group('terminal.search')
  self.rect(x,y,360,44,'url(#mist-glass)',14,id='terminal.search.panel',extra='filter="url(#mist-raised)" stroke="#D6D7E1" stroke-width=".75"')
  self.rect(x+6,y+6,226,32,'url(#mist-glass)',16,id='terminal.search.query',extra='stroke="#4F5ED9" stroke-opacity=".44" stroke-width=".75"')
  self.text(x+18,y+26,'syntax is ok',12)
  self.text(x+249,y+26,'1/1',11,P['fg2'])
  for i,(icon,label) in enumerate([('up','上一个匹配 · ⇧Enter'),('down','下一个匹配 · Enter'),('x','关闭搜索 · Esc')]):
   left=x+274+26*i
   self.group('terminal.search.'+icon);self.title(label)
   self.rect(left,y+10,24,24,'url(#mist-glass)',12,extra='stroke="#FFFFFF" stroke-width=".75"')
   self.icon('patch-'+icon,left+4,y+14,16,P['fg2'])
   self.end()
  self.end()
 def command_palette(self):
  rows=[('prod-web-01','admin@10.0.1.8','server'),('prod-web-02','admin@10.0.1.9','server'),
        ('prod-db-01','admin@10.0.1.12','server'),('prod-bastion','admin@10.0.1.2','server'),
        ('dev-api-01','admin@10.0.2.3','server'),('项目文件','SFTP','folder'),
        ('dev-cache-01','admin@10.0.2.6','server'),('本地','终端','terminal')]
  w,h=560,464
  x,y=(self.w-w)//2,(self.h-h)//2
  self.group('command.palette')
  self.rect(0,0,self.w,self.h,'#18181B',id='command.palette.backdrop',extra='fill-opacity=".12"')
  self.rect(x,y,w,h,'url(#mist-glass)',16,id='command.palette.panel',extra='filter="url(#mist-modal-shadow)" stroke="#D6D7E1" stroke-width=".75"')
  self.icon('sidebar-search',x+24,y+28,16,P['fg2'])
  self.text(x+52,y+41,'搜索主机、页签、主题或设置',16,P['fg2'],id='command.palette.query')
  self.rect(x+12,y+66,w-24,36,'#E7E7F0',18,id='command.palette.filters',extra='fill-opacity=".72"')
  for i,mode in enumerate(['全部','主机','页签','主题','设置与操作']):
   left=x+15+i*106
   if i==0:self.rect(left,y+69,106,30,'url(#mist-selection)',15,extra='filter="url(#mist-raised)"')
   self.text(left+53,y+89,mode,12,P['fg'],500,extra='text-anchor="middle"')
  for i,(label,detail,icon) in enumerate(rows):
   top=y+114+42*i
   if i==0:self.rect(x+12,top,w-24,40,'url(#mist-selection)',10,id='command.palette.selected',extra='stroke="#FFFFFF" stroke-width=".75"')
   self.icon('patch-'+icon,x+24,top+12,16,P['fg2'])
   self.text(x+52,top+16,label,12.5,P['fg'],600)
   self.text(x+52,top+31,detail,10.5,P['fg2'])
  self.end()
 def save(self,name,palette=False):
  self.sidebar();self.terminal();self.ai_strip();self.toolbar()
  if self.terminal_find:self.find_bar()
  if palette:self.command_palette()
  self.end()
  self.rect(.5,.5,self.w-1,self.h-1,'none',17.5,id='window.frame',extra='stroke="#D4D4D8" stroke-width="1"')
  self.write(name)


SETTINGS_NAV=[
 ('外观主题','appearance','palette'),('终端配置','terminal','terminal'),('快捷键','keys','keyboard'),
 ('SSH 与网络','ssh','network'),('文件传输','transfer','download'),('AI 模型服务','ai.models','bot'),
 ('AI 助手行为','ai','messages-square'),('AI 子 Agent','ai.children','user-round'),
 ('AI 上下文','ai.context','layers'),('协议插件','plugins','puzzle'),('通知','notifications','bell'),
 ('数据与日志','data','file-text'),('关于与更新','updates','info'),
]
PATCH_ICONS={icon for _,_,icon in SETTINGS_NAV}|{
 'arrow-up','arrow-down','chevron-left','chevron-right','x','settings','search','folder','server',
}
PATCH_DEFS=''.join(sidebar_icon(icon,icon).replace('id="sidebar-','id="patch-',1) for icon in sorted(PATCH_ICONS))
PATCH_DEFS+=sidebar_icon('arrow-up','up').replace('id="sidebar-','id="patch-',1)
PATCH_DEFS+=sidebar_icon('arrow-down','down').replace('id="sidebar-','id="patch-',1)
PATCH_DEFS+='<filter id="mist-modal-shadow" x="-12%" y="-12%" width="124%" height="130%"><feDropShadow dx="0" dy="14" stdDeviation="16" flood-color="#18181B" flood-opacity=".18"/></filter>'


class SettingsScreen(Drawing):
 def __init__(self,page,description):
  self.parts=[]
  self.page=page
  self.add('<svg xmlns="http://www.w3.org/2000/svg" width="900" height="640" viewBox="0 0 900 640" fill="none"><title>偏好设置 · '+escape(page)+'</title>')
  glass=''.join(re.findall(r'<(?:linearGradient|filter) id="mist-(?:pane|glass|selection|raised)".*?</(?:linearGradient|filter)>',DEFS,flags=re.S))
  self.add(f'<defs>{glass}{PATCH_DEFS}<style>text{{font-family:system-ui,"PingFang SC",sans-serif}}.mono{{font-family:Monaco,"PingFang SC",monospace}}</style></defs>')
  self.rect(.375,.375,899.25,639.25,'url(#mist-pane)',16,id='settings.panel',extra='stroke="#D6D7E1" stroke-width=".75"')
  self.icon('patch-settings',20,21,17,P['accent'])
  self.text(47,35,'偏好设置',13.5,P['fg'],700)
  self.rect(224,15,60,30,'url(#mist-glass)',15,id='settings.history',extra='stroke="#E0E0E8" stroke-width=".75"')
  self.icon('patch-chevron-left',232,22,16,P['fg2'])
  self.icon('patch-chevron-right',260,22,16,'#A2A2AD')
  self.rect(852,16,28,28,'url(#mist-glass)',14,id='settings.close')
  self.icon('patch-x',858.5,22.5,15,P['fg2'])
  self.rect(8,68,192,564,'url(#mist-glass)',12,id='settings.navigation',extra='filter="url(#mist-raised)" stroke="#FFFFFF" stroke-width=".75"')
  self.rect(18,82,172,32,'#E4E5ED',16,id='settings.search',extra='fill-opacity=".74"')
  self.icon('patch-search',28,90,16,P['fg2'])
  self.text(50,102,'搜索设置…',12,P['fg2'])
  for i,(label,key,icon) in enumerate(SETTINGS_NAV):
   top=124+36*i
   if page==label:self.rect(18,top,172,34,'url(#mist-selection)',17,id='settings.nav.'+key,extra='filter="url(#mist-raised)" stroke="#FFFFFF" stroke-width=".75"')
   self.icon('patch-'+icon,28,top+9,16,P['accent_ink'] if page==label else P['fg2'])
   self.text(54,top+21,label,12,P['fg'],600 if page==label else 400)
  self.text(232,92,page,18,P['fg'],700)
  self.text(232,112,description,11.5,P['fg2'])
  for x,w,label in [(232,108,'恢复默认…'),(654,106,'撤销更改'),(768,108,'保存更改')]:
   self.rect(x,596,w,34,'url(#mist-glass)',17,extra='stroke="#E0E0E8" stroke-width=".75"')
   self.text(x+w/2,617,label,12,P['fg2'],500,extra='text-anchor="middle"')
 def toggle(self,x,y,on):
  self.rect(x,y,30,18,P['accent'] if on else '#CED0DC',9)
  self.dot(x+(21 if on else 9),y+9,7,'#FFFFFF')
 def terminal(self):
  self.rect(232,141,644,409,'#FFFFFF',11,id='settings.appearance.font',extra='stroke="#E7E7EF" stroke-width=".75"')
  for i,(label,on) in enumerate([('字体平滑',False),('线性抗锯齿校正',False),('字体连字',True),('增强文本对比度',False),('强制主题色板',False),('Display P3 广色域',False)]):
   top=153+38*i
   self.text(248,top+18,label,13)
   self.toggle(830,top+4,on)
  self.text(248,400,'光标样式',13)
  self.rect(642,379,218,30,'url(#mist-glass)',8)
  self.text(653,398,'竖线',12)
  self.rect(248,426,612,108,'#FAFAFC',10,id='settings.font.preview',extra='stroke="#E0E0E8" stroke-width=".75"')
  self.add('<g class="mono" font-size="13"><text x="260" y="452"><tspan fill="#146D58">~/zerowork main $ </tspan><tspan fill="#18181B">zig build test</tspan></text>')
  self.rect(502,438,2,18,P['accent'],1)
  self.add('<text x="260" y="472"><tspan fill="#8D6100" font-style="italic">warning:</tspan><tspan fill="#18181B"> deprecated =&gt; </tspan><tspan fill="#BB3333" font-weight="700">exit 1</tspan></text>')
  self.text(260,492,'All 80 themes passed! (1.24 sec) · 中文',13,P['ok_ink'],700,extra='class="mono"')
  self.end()
 def appearance(self):
  self.text(232,154,'材质风格',13,P['fg'],600)
  for i,(mode,name,surface) in enumerate([('modern','现代玻璃','#EBEDFA'),('blend_theme','融合主题','#E9E8F4'),('use_theme','原始主题','#F2F2F5')]):
   x=232+i*217
   self.rect(x,168,210,86,'url(#mist-selection)' if i==1 else 'url(#mist-glass)',10,id='settings.segment.surface_style.'+mode,extra='stroke="#FFFFFF" stroke-width=".75"')
   self.rect(x+8,177,194,52,surface,6,id='settings.material.sample.'+mode)
   self.rect(x+13,182,184,9,'#FDFDFF',4)
   self.dot(x+19,186.5,2,P['fg2'])
   self.rect(x+25,185,60,3,P['accent'],1.5)
   self.rect(x+13,195,54,29,'#F9F9FC',4)
   self.rect(x+71,195,126,29,'#FDFDFF',4)
   for y in [201,208,215]:
    self.rect(x+80,y,65 if y==208 else 42,2,'#A6A9C6',1)
   self.text(x+105,246,name,12,P['fg'],500,extra='text-anchor="middle"')
  for j,(label,options) in enumerate([('界面密度',('舒展','紧凑')),('顶栏工具',('常驻','悬停显示'))]):
   top=270+44*j
   self.text(232,top+20,label,13)
   self.rect(666,top,210,32,'#E7E7F0',16)
   self.rect(669,top+3,102,26,'url(#mist-selection)',13,extra='filter="url(#mist-raised)"')
   for i,option in enumerate(options):
    self.text(720+102*i,top+20,option,12,P['fg'],500,extra='text-anchor="middle"')
  for i,(label,value) in enumerate([('透明度','0%'),('模糊','0 pt')]):
   top=380+50*i
   self.text(248,top+21,label,13)
   self.rect(610,top+14,162,4,'#D0D1E1',2)
   self.rect(602,top+8,26,16,'url(#mist-glass)',8,extra='stroke="#FFFFFF" stroke-width=".75"')
   self.text(852,top+21,value,12,P['fg2'],extra='text-anchor="end"')
 def notifications(self):
  self.text(232,151,'事件提醒',13,P['fg'],600)
  for i,(label,on) in enumerate([('后台传输完成',False),('持续连接故障',True),('后台 AI 任务完成',False),('终端 Bell 声音',False)]):
   top=164+44*i
   self.rect(232,top,644,40,'#FAFAFC',8)
   self.text(244,top+24,label,12)
   self.toggle(830,top+11,on)
  self.text(232,371,'弹出位置',13,P['fg'],600)
  self.rect(232,383,158,92,'url(#mist-glass)',8,id='settings.notify.position',extra='stroke="#D6D7E1" stroke-width=".75"')
  for line,top in [('top',400),('bottom',458)]:
   for col,left in [('left',248),('center',311),('right',374)]:
    selected=line=='top' and col=='right'
    self.dot(left,top,5,P['accent'] if selected else '#FAFAFC',id='settings.notify.position.'+line+'_'+col,extra='stroke="#9FA4BD" stroke-width=".75"')
  self.text(232,510,'注意标记与勿扰',13,P['fg'],600)
  self.text(244,542,'后台标签图标跳动',12)
  self.toggle(830,529,True)
  self.text(244,569,'勿扰时段',12)
  self.text(756,569,'22:00-08:00',12,P['fg2'])

if __name__=='__main__':
 DEFS+=PATCH_DEFS
 # The reviewed file is this script's own input, so re-running it must not stack
 # a second copy of every symbol; keep one definition per id.
 DEFS=_dedupe_defs(DEFS)
 Screen(1440,900).save('mist-workspace.svg')
 Screen(860,480,True).save('mist-workspace-compact.svg')
 Screen(860,480,True,tools_expanded=True).save('mist-workspace-compact-expanded.svg')
 Screen(1440,900,immersion='hidden').save('mist-workspace-immersive.svg')
 Screen(1440,900,immersion='revealed').save('mist-workspace-immersive-revealed.svg')
 Screen(1440,900,search=True,terminal_find=True).save('mist-terminal-search.svg')
 Screen(1440,900).save('mist-command-palette.svg',palette=True)
 for page,description,view in [
  ('终端配置','字体、光标与终端显示；保存后全局生效','terminal'),
  ('外观主题','应用图标、主题与背景设置；保存后全局生效','appearance'),
  ('通知','事件通知、标签提醒与勿扰时段','notifications'),
 ]:
  settings=SettingsScreen(page,description)
  getattr(settings,view)()
  settings.write('mist-settings-'+view+'.svg')
