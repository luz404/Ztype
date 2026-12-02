#!/usr/bin/env python3
"""Generate Ztype's professional-domain dictionaries (#40). Developer tool only.

    python3 scripts/prepare_domain_lexicon.py --fetch         # pinned inputs -> .cache/domain-lexicon/
    python3 scripts/prepare_domain_lexicon.py --extract-nhsa  # PDF -> engine/domain-lexicon/nhsa-2025-names.txt
    python3 scripts/prepare_domain_lexicon.py                 # write the two dictionaries + lock outputs
    python3 scripts/prepare_domain_lexicon.py --check         # regenerate in memory, compare with the repo

Outputs (committed; the app never runs this script):
  engine/share/quiet_domain.dict.yaml    always on: 医药, 生物学术语, 计算机, AI, 新能源汽车, 品牌商标
  engine/share/quiet_taxonomy.dict.yaml  default off: 生物分类名 (××属、××科), separate translator + switch

Sources, all pinned in engine/domain-lexicon.lock.json (URL + SHA-256):
  * zhwiki titles: felixonmars/fcitx5-pinyin-zhwiki 0.3.1 / 20261018 via the Arch Linux package
    rime-pinyin-zhwiki (same data). CC BY-SA 4.0 (Wikipedia text licence). Only a domain subset
    is taken; NO zhwiki reading is used - every word is re-annotated here.
  * 国家医保药品目录（2025年版）附件 PDF: generic names only (official document, not copyrightable).
  * THUOCL medical (MIT), supplement only.
  * Hand tables in engine/domain-lexicon/: drug trade names and brands (each row has a source URL),
    reading overrides (人工校对表).
Words already in the pinned rime-ice dictionaries are skipped (no duplicate, no reweighting),
except that a missing 泊 bo/po reading is added for drug names (卡泊芬净 ka bo fen jing).

Dev-only Python packages (pinned, never bundled): pypinyin 0.55.0, zstandard 0.25.0, pypdf 6.21.4,
installed by --fetch into .cache/domain-lexicon/pylib.
"""
import argparse
import hashlib
import io
import itertools
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENGINE = ROOT / 'engine'
DATA = ENGINE / 'domain-lexicon'
CACHE = ROOT / '.cache' / 'domain-lexicon'
LOCK = ENGINE / 'domain-lexicon.lock.json'
OUT_DOMAIN = ENGINE / 'share' / 'quiet_domain.dict.yaml'
OUT_TAXONOMY = ENGINE / 'share' / 'quiet_taxonomy.dict.yaml'
NHSA_NAMES = DATA / 'nhsa-2025-names.txt'
REVIEW = ROOT / 'build' / 'domain-lexicon' / 'review.tsv'
PYLIB = CACHE / 'pylib'
PINNED_PACKAGES = ['pypinyin==0.55.0', 'zstandard==0.25.0', 'pypdf==6.21.4']

# Weights. rime-ice: base common words 10^3..10^5, ext/tencent 100. Everything here stays below
# that, so a domain word only shows up when the typed code has no common full word competing.
WEIGHT_WIKI = 10        # zhwiki / THUOCL subsets and the taxonomy dictionary
WEIGHT_LISTED = 30      # 医保目录 generic names, hand tables (drug trade names, brands)
WEIGHT_READING = 10     # extra 泊 reading for a drug name already in rime-ice

HAN = re.compile(r'^[一-鿿]+$')
# Taiwan / Hong Kong usage that zhwiki's simplification keeps; drop such titles.
REGIONAL = re.compile(r'演算法|程式|软体|硬体|数位|资料库|资讯|萤光|爱滋|马可夫|乱数|布林|伺服器|网路|'
                      r'记忆体|介面|物件|单株抗体|胺酸|醯|甯|麻痺|雷射|晶片|处理器单元|档案系统|作业系统|'
                      r'韧体|位元|演算|叁|著')
# Titles of works, events, organisations etc. that happen to end in a domain suffix.
NOISE = re.compile(r'影片|唱片|照片|电影|歌曲|专辑|游戏|小说|动画|漫画|乐队|组合|节目|系列|事件|主义|'
                   r'中国|美国|日本|台湾|香港|北京|上海|国家|世界|大学|学院|公司|协会|我们|你|我|他的|她|'
                   r'爱情|恋爱|少女|少年|先生|小姐|大战|传说|物语|之|的')

DOMAINS = [
    ('医药', re.compile(
        r'(肽|单抗|替尼|替布|芬净|沙坦|普利|洛尔|地平|他汀|格列净|格列汀|格列酮|格鲁肽|那肽|司琼|拉唑|'
        r'昔布|奈德|米松|沙星|霉素|西林|培南|曲坦|替丁|洛韦|拉韦|瑞韦|布韦|司韦|他韦|匹韦|普韦|那韦|'
        r'唑|嗪|啶|胺|酮|苷|胰岛素|干扰素|白介素|抑制剂|拮抗剂|激动剂|阻滞剂|阻断剂|类毒素|疫苗|'
        r'病毒|杆菌|球菌|螺旋体|支原体|衣原体|真菌|综合征|综合症|病|症|炎|瘤|癌|癣|疹|中毒|畸形|'
        r'缺乏症|衰竭|梗死|梗塞|狭窄|硬化|结石|溃疡|囊肿|息肉|切除术|成形术|吻合术|置换术|造口术|'
        r'移植术|穿刺术|修复术|重建术|搭桥术|介入术)$')),
    ('生物学术语', re.compile(
        r'(蛋白|蛋白酶|酶|激酶|受体|基因|抗体|抗原|细胞|生长因子|转录因子|凝血因子|坏死因子|通路|'
        r'核酸|核苷酸|核糖体|多糖|多肽|氨基酸|染色体|线粒体|叶绿体|质粒|噬菌体|转运体|离子通道|'
        r'激素|细胞器|细胞膜|细胞核|细胞质|胚胎|突变|甲基化|磷酸化|糖基化|泛素化)$')),
    ('计算机', re.compile(
        r'(算法|编程语言|程序设计语言|操作系统|数据库|数据库管理系统|处理器|微处理器|指令集|文件系统|'
        r'编译器|解释器|虚拟机|内核|芯片|服务器|存储器|寄存器|总线|加密|散列函数|哈希函数|数据结构|'
        r'虚拟化|漏洞|恶意软件|计算机病毒|浏览器|中间件|网关|防火墙|路由器|交换机|固件|驱动程序|'
        r'开源软件|编程|设计模式|协议栈|字符编码|图形处理器|计算机|超级计算机|量子计算|'
        r'闪存|固态硬盘|硬盘|软件|'
        r'(?:传输|通信|网络|路由|认证|加密|控制|消息|文件|邮件|数据报|超文本|发现|握手|会话|时间|'
        r'应用层|传送|访问|管理|安全)协议)$')),
    ('AI', re.compile(
        r'(神经网络|语言模型|大模型|生成模型|扩散模型|预训练模型|基础模型|推理模型|多模态模型|视觉模型|'
        r'机器学习|深度学习|强化学习|迁移学习|联邦学习|元学习|表示学习|对比学习|监督学习|集成学习|'
        r'人工智能|智能体|(?:人形|工业|服务|手术|协作|聊天|仿生|四足|双足|具身|扫地)机器人|向量机|决策树|随机森林|嵌入|注意力机制|自注意力|'
        r'图像识别|语音识别|人脸识别|模式识别|字符识别|分类器|生成器|判别器|聚类|知识图谱|'
        r'自然语言处理|计算机视觉|语音合成|机器翻译|数据集|数据挖掘|损失函数|激活函数|知识蒸馏|'
        r'提示工程|检索增强生成|对抗网络|编码器|解码器)$')),
    ('新能源汽车', re.compile(
        r'(电池|锂电池|动力电池|燃料电池|固态电池|电动车|电动汽车|新能源汽车|混合动力|混合动力汽车|'
        r'增程器|充电桩|充电站|换电站|驱动电机|轮毂电机|电驱|电控|热管理|热泵|自动驾驶|辅助驾驶|'
        r'智能驾驶|无人驾驶|激光雷达|毫米波雷达|座舱|智能座舱|线控|一体化压铸|新能源车)$')),
]
TAXONOMY = re.compile(r'(属|科|亚科|总科|亚目|形目|翅目|目|纲|亚纲|亚属|亚族|动物门|植物门|菌门)$')
TAXONOMY_NOT = re.compile(
    r'(节目|项目|书目|题目|剧目|名目|栏目|曲目|账目|条目|细目|纲目|面目|眉目|耳目|盲目|醒目|瞩目|夺目|'
    r'外科|内科|学科|专科|百科|本科|理科|文科|工科|医科|牙科|儿科|妇科|眼科|骨科|教科|分科|'
    r'斯科|尔科|茨科|夫科|兹科|维科|奇科|金属|家属|亲属|附属|隶属|下属|直属|部属|所属|军属|眷属|'
    r'从属|归属|专属|纯属|实属|系属|领属|遗属|烈属|贵金属|总纲|大纲|提纲|党纲|政纲)$')

# Salt prefixes and dosage-form suffixes stripped from 医保目录 product names.
SALTS = ('对甲苯磺酸', '二甲磺酸', '羟乙磺酸', '门冬氨酸', '盐酸', '硫酸', '磷酸', '甲磺酸', '马来酸',
         '富马酸', '琥珀酸', '酒石酸', '枸橼酸', '苯磺酸', '苯甲酸', '醋酸', '乙酸', '氢溴酸', '硝酸',
         '乳酸', '甲苯磺酸', '脯氨酸', '赖氨酸', '葡甲胺', '依地酸')
FORMS = ('口服常释剂型', '缓释控释剂型', '干混悬剂', '混悬液', '口服溶液', '口服液', '口溶膜', '注射液',
         '注射剂', '缓释片', '控释片', '肠溶片', '分散片', '咀嚼片', '泡腾片', '含片', '软胶囊', '肠溶胶囊',
         '缓释胶囊', '胶囊', '颗粒', '滴丸', '水丸', '蜜丸', '浓缩丸', '丸', '散', '片', '膏', '贴剂',
         '贴膏', '喷雾剂', '气雾剂', '吸入剂', '吸入粉雾剂', '滴眼液', '滴耳液', '滴鼻液', '滴剂', '栓',
         '乳膏', '软膏', '凝胶', '合剂', '糖浆', '酊', '酊剂', '搽剂', '洗剂', '溶液', '乳剂', '粉针剂', '口服')


def log(*args):
    print(*args, file=sys.stderr)


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def load_lock():
    return json.loads(LOCK.read_text(encoding='utf-8'))


def use_pylib():
    if PYLIB.is_dir() and str(PYLIB) not in sys.path:
        sys.path.insert(0, str(PYLIB))


# ---------------------------------------------------------------- inputs

def fetch():
    sys.path.insert(0, str(ENGINE))
    import fetch as engine_fetch  # same pinned-download routine as engine/fetch.py
    lock = load_lock()
    for entry in lock['inputs']:
        engine_fetch.download_entry(entry, CACHE / entry['path'], label=entry['path'], log=log)
    subprocess.run([sys.executable, '-m', 'pip', 'install', '--quiet', '--target', str(PYLIB)]
                   + PINNED_PACKAGES, check=True)
    zhwiki_text()  # verifies the extracted member
    log('PASS: domain lexicon inputs in', CACHE)


def read_input(name):
    lock = load_lock()
    entry = next(e for e in lock['inputs'] if e['name'] == name)
    path = CACHE / entry['path']
    if not path.is_file():
        raise SystemExit(f'missing {path}; run --fetch')
    data = path.read_bytes()
    if sha256(data) != entry['sha256']:
        raise SystemExit(f'{path} differs from the pinned SHA-256')
    return entry, data


def zhwiki_text():
    entry, data = read_input('zhwiki')
    use_pylib()
    import tarfile
    import zstandard
    raw = zstandard.ZstdDecompressor().stream_reader(io.BytesIO(data)).read()
    with tarfile.open(fileobj=io.BytesIO(raw)) as bundle:
        member = bundle.extractfile(entry['member']).read()
    if sha256(member) != entry['member_sha256']:
        raise SystemExit('zhwiki member SHA-256 differs from the lock')
    return member.decode('utf-8')


def zhwiki_words():
    words = []
    started = False
    for line in zhwiki_text().splitlines():
        if not started:
            started = line.startswith('...')
            continue
        word = line.split('\t', 1)[0]
        if word:
            words.append(word)  # the zhwiki reading column is deliberately ignored
    return words


def thuocl_words():
    _, data = read_input('thuocl_medical')
    return [line.split('\t')[0].strip() for line in data.decode('utf-8').splitlines() if line.strip()]


def extract_nhsa():
    """Generic names from the 2025 NHSA catalogue PDF (西药, 中成药, 谈判药品 sections)."""
    _, data = read_input('nhsa_2025')
    use_pylib()
    import pypdf
    reader = pypdf.PdfReader(io.BytesIO(data))
    names = set()
    row = re.compile(r'^[甲乙]\s+(?:\d+|★\s*\(\d+\))\s+(\S+)')
    # Printed page numbers: 西药 8-81, 中成药 82-124, 谈判药品 125-190, 中药饮片 191- (skipped).
    for page in reader.pages:
        text = page.extract_text() or ''
        number = re.search(r'第\s*(\d+)\s*页', text)
        if not number or not 8 <= int(number.group(1)) <= 190:
            continue
        for line in text.splitlines():
            match = row.match(line.strip())
            if match:
                for name in product_names(match.group(1)):
                    names.add(name)
    lines = ['# 国家基本医疗保险、生育保险和工伤保险药品目录（2025年版）附件 1 抽出的药品名（只含名称）。',
             '# 生成：python3 scripts/prepare_domain_lexicon.py --extract-nhsa；来源与 SHA-256 见 engine/domain-lexicon.lock.json。']
    NHSA_NAMES.write_text('\n'.join(lines + sorted(names)) + '\n', encoding='utf-8')
    log(NHSA_NAMES, len(names))


def product_names(raw):
    """'盐酸二甲双胍缓释片(Ⅳ)' -> {'二甲双胍', '盐酸二甲双胍'}; '复方甘草甜素(复方甘草酸苷)' -> both."""
    raw = re.sub(r'[*＊★]', '', raw)
    raw = re.sub(r'\((?:[ⅠⅡⅢⅣⅤⅥⅦⅧⅨⅩ]+|冻干|[^)]*、[^)]*)\)', '', raw)
    parts = re.findall(r'[^()]+', raw)
    out = set()
    for part in parts:
        part = re.sub(r'[ⅠⅡⅢⅣⅤⅥⅦⅧⅨⅩαβγ0-9A-Za-z\-/.%]+$', '', part)
        for _ in range(2):
            for form in sorted(FORMS, key=len, reverse=True):
                if part.endswith(form) and len(part) - len(form) >= 2:
                    part = part[:-len(form)]
                    break
        part = part[3:] if part.startswith('注射用') else part
        half = len(part) // 2
        if not HAN.match(part) or '注射' in part or (len(part) % 2 == 0 and part[:half] == part[half:]):
            continue
        stem = part
        for salt in sorted(SALTS, key=len, reverse=True):
            if stem.startswith(salt) and len(stem) - len(salt) >= 2:
                stem = stem[len(salt):]
                break
        for name in {part, stem}:
            if 3 <= len(name) <= 14 and HAN.match(name):
                out.add(name)
    return out


def nhsa_names():
    return [line.strip() for line in NHSA_NAMES.read_text(encoding='utf-8').splitlines()
            if line.strip() and not line.startswith('#')]


def read_tsv(path):
    rows = []
    lines = [line for line in path.read_text(encoding='utf-8').splitlines()
             if line.strip() and not line.startswith('#')]
    header = lines[0].split('\t')
    for line in lines[1:]:
        cells = line.split('\t')
        rows.append(dict(zip(header, cells + [''] * (len(header) - len(cells)))))
    return rows


# ---------------------------------------------------------------- rime-ice + readings

class RimeIce:
    def __init__(self):
        self.words = set()
        self.readings = {}       # word -> {reading: weight} from files with explicit pinyin
        self.char_readings = {}  # char -> {syllable: weight} from 8105
        self.sources = {}
        for name in ('8105', 'base', 'ext', 'tencent'):
            path = ENGINE / 'share' / 'cn_dicts' / f'{name}.dict.yaml'
            data = path.read_bytes()
            self.sources[name] = sha256(data)
            started = False
            for line in data.decode('utf-8').splitlines():
                if not started:
                    started = line.startswith('...')
                    continue
                if not line or line.startswith('#'):
                    continue
                cells = line.split('\t')
                word = cells[0]
                self.words.add(word)
                if len(cells) >= 2 and re.match(r'^[a-z ]+$', cells[1]):
                    weight = int(cells[2]) if len(cells) > 2 and cells[2].isdigit() else 0
                    table = self.readings.setdefault(word, {})
                    table[cells[1]] = max(weight, table.get(cells[1], 0))
                    if name == '8105' and len(word) == 1:
                        self.char_readings.setdefault(word, {})[cells[1]] = weight
        self.syllables = {s for table in self.char_readings.values() for s in table}
        self.chars = set(self.char_readings)
        self.max_len = 8

    def best(self, word):
        table = self.readings.get(word)
        return max(table, key=lambda r: (table[r], r)) if table else None

    def polyphone(self, char):
        table = self.char_readings.get(char, {})
        total = sum(table.values()) or 1
        return sum(1 for w in table.values() if w / total >= 0.05) >= 2


class Annotator:
    def __init__(self, ice, overrides):
        use_pylib()
        from pypinyin import Style, lazy_pinyin
        self.lazy_pinyin, self.style = lazy_pinyin, Style.NORMAL
        self.ice = ice
        self.char_rules = {}   # char -> [readings] for positions not covered by a rime-ice word
        self.word_rules = {}   # word -> [full readings]
        self.final_rules = {}  # (domain, char) -> reading when the char ends the word
        for row in overrides:
            kind, key, value = row['类型'], row['键'], row['读音']
            values = [v.strip() for v in value.split('|') if v.strip()]
            if kind == '字':
                self.char_rules[key] = values
            elif kind == '词':
                self.word_rules[key] = values
            elif kind == '词尾':
                domain, char = key.split(':')
                self.final_rules[(domain, char)] = values[0]
        self.review = []

    def segments(self, word):
        """Forward maximum matching against rime-ice words that have explicit readings."""
        covered = [None] * len(word)
        i = 0
        while i < len(word):
            for size in range(min(self.ice.max_len, len(word) - i), 1, -1):
                reading = self.ice.best(word[i:i + size])
                if reading and len(reading.split()) == size:
                    for k, syllable in enumerate(reading.split()):
                        covered[i + k] = syllable
                    i += size
                    break
            else:
                i += 1
        return covered

    def __call__(self, word, domain):
        if word in self.word_rules:
            return self.word_rules[word]
        guess = [s.replace('ü', 'v') for s in self.lazy_pinyin(word, style=self.style, errors='ignore')]
        if len(guess) != len(word):
            return []
        covered = self.segments(word)
        options = []
        doubtful = False
        for i, char in enumerate(word):
            if covered[i]:
                options.append([covered[i]])
            elif i == len(word) - 1 and (domain, char) in self.final_rules:
                options.append([self.final_rules[(domain, char)]])
            elif char in self.char_rules:
                options.append(self.char_rules[char])
            else:
                options.append([guess[i]])
                doubtful = doubtful or self.ice.polyphone(char)
        readings = []
        for combo in itertools.product(*options):
            if all(s in self.ice.syllables for s in combo):
                readings.append(' '.join(combo))
        if doubtful and readings:
            self.review.append((domain, word, readings[0]))
        return readings[:4]


# ---------------------------------------------------------------- selection

def eligible(word, ice):
    return (HAN.match(word) and all(c in ice.chars for c in word)
            and not REGIONAL.search(word) and word not in ice.words)


def build():
    ice = RimeIce()
    annotate = Annotator(ice, read_tsv(DATA / 'readings.tsv'))
    entries = {}   # (word, reading) -> (weight, domain)
    stats = {}
    skipped_existing = {}

    def add(word, domain, weight, readings=None):
        readings = readings if readings is not None else annotate(word, domain)
        if not readings:
            return False
        for reading in readings:
            key = (word, reading)
            if key not in entries or entries[key][0] < weight:
                entries[key] = (weight, domain)
        return True

    # 1. Hand tables: brands and drug trade names (reading written by hand), with sources.
    for row in read_tsv(DATA / 'brands.tsv'):
        word, domain = row['品牌'], '品牌商标'
        if word in ice.words:
            skipped_existing[domain] = skipped_existing.get(domain, 0) + 1
            continue
        add(word, domain, WEIGHT_LISTED, [r.strip() for r in row['拼音'].split('|')])
    drug_generics = set()
    for row in read_tsv(DATA / 'drug-brands.tsv'):
        drug_generics.add(row['通用名'])
        if row['商品名'] in ice.words:
            skipped_existing['医药'] = skipped_existing.get('医药', 0) + 1
            continue
        add(row['商品名'], '医药', WEIGHT_LISTED, [r.strip() for r in row['拼音'].split('|')])
    # 2. 医保目录 generic names and the trade-name table's generic names.
    listed = set(nhsa_names()) | drug_generics
    for word in sorted(listed):
        if eligible(word, ice):
            add(word, '医药', WEIGHT_LISTED)
    # 3. zhwiki domain subsets (3+ characters; two-character words only come from hand tables,
    #    except taxon names, which live in the default-off table).
    taxonomy = {}
    for word in zhwiki_words():
        if not (2 <= len(word) <= 12) or not eligible(word, ice) or word in taxonomy:
            continue
        if NOISE.search(word):
            continue
        for domain, pattern in DOMAINS:
            if len(word) >= 3 and pattern.search(word):
                add(word, domain, WEIGHT_WIKI)
                break
        else:
            # Taxon names may be two characters (鼬科, 兰属); that table is off by default.
            if TAXONOMY.search(word) and not TAXONOMY_NOT.search(word):
                taxonomy[word] = annotate(word, '生物分类名')
    # 4. THUOCL medical: supplement (it predates most new drugs).
    for word in thuocl_words():
        if 3 <= len(word) <= 12 and eligible(word, ice) and not NOISE.search(word):
            add(word, '医药', WEIGHT_WIKI)
    # 5. Missing 泊 reading for drug names already in rime-ice (卡泊芬净 is only ka po fen jing).
    med = DOMAINS[0][1]
    extra_readings = 0
    for word, table in ice.readings.items():
        if '泊' not in word or len(word) < 3 or not (med.search(word) or word in listed):
            continue
        have = set(table)
        for reading in list(have):
            syllables = reading.split()
            if len(syllables) != len(word):
                continue
            for i, char in enumerate(word):
                if char == '泊' and syllables[i] in ('po', 'bo'):
                    other = syllables[:i] + ['bo' if syllables[i] == 'po' else 'po'] + syllables[i + 1:]
                    other = ' '.join(other)
                    if other not in have and (word, other) not in entries:
                        entries[(word, other)] = (WEIGHT_READING, '医药')
                        extra_readings += 1
    for (word, reading), (weight, domain) in entries.items():
        stats.setdefault(domain, set()).add(word)
    return ice, annotate, entries, taxonomy, stats, skipped_existing, extra_readings


# ---------------------------------------------------------------- output

def header(name, title, lock, ice, counts, entry_count):
    sources = {e['name']: e for e in lock['inputs']}
    lines = [
        f'# Ztype {title}. Generated by scripts/prepare_domain_lexicon.py (#40); do not hand-edit.',
        '# Licence: CC BY-SA 4.0 (https://creativecommons.org/licenses/by-sa/4.0/). Contains a subset of',
        '# Chinese Wikipedia article titles (Wikipedia contributors, via felixonmars/fcitx5-pinyin-zhwiki);',
        '# see engine/licenses/zhwiki-ATTRIBUTION.txt. Readings are Ztype\'s own annotation, not zhwiki\'s.',
        f'# zhwiki: {sources["zhwiki"]["release"]} sha256 {sources["zhwiki"]["member_sha256"]}',
    ]
    if name == 'quiet_domain':
        lines += [
            f'# 国家医保药品目录 2025: sha256 {sources["nhsa_2025"]["sha256"]} (names only)',
            f'# THUOCL medical (MIT): commit {sources["thuocl_medical"]["commit"]} sha256 {sources["thuocl_medical"]["sha256"]}',
            '# Hand tables (sources per row): engine/domain-lexicon/drug-brands.tsv, brands.tsv; readings.tsv.',
        ]
    lines.append('# rime-ice dedupe base: ' + ', '.join(f'{k} {v[:12]}' for k, v in sorted(ice.sources.items())))
    lines.append('# Words per domain: ' + ', '.join(f'{k} {v}' for k, v in counts.items()) + f'; entries {entry_count}')
    lines += ['---', f'name: {name}', f'version: "{lock["version"]}"', 'sort: by_weight', '...']
    return '\n'.join(lines) + '\n'


def render():
    lock = load_lock()
    ice, annotate, entries, taxonomy, stats, skipped, extra = build()
    order = [d for d, _ in DOMAINS] + ['品牌商标']
    counts = {d: len(stats.get(d, ())) for d in order}
    rows = sorted(entries.items(), key=lambda kv: (order.index(kv[1][1]) if kv[1][1] in order else 99,
                                                   kv[0][0], kv[0][1]))
    body = ''.join(f'{w}\t{r}\t{wt}\n' for (w, r), (wt, _) in rows)
    domain_text = header('quiet_domain', 'professional-domain dictionary (always on)', lock, ice,
                         counts, len(rows)) + body
    tax_rows = sorted((w, r) for w, rs in taxonomy.items() for r in rs)
    tax_counts = {'生物分类名': len({w for w, _ in tax_rows})}
    tax_text = header('quiet_taxonomy', 'biological taxon names (off by default)', lock, ice,
                      tax_counts, len(tax_rows)) + ''.join(f'{w}\t{r}\t{WEIGHT_WIKI}\n' for w, r in tax_rows)
    summary = {'words': {**counts, **tax_counts}, 'entries': {'quiet_domain': len(rows),
               'quiet_taxonomy': len(tax_rows)}, 'already_in_rime_ice': skipped,
               'extra_bo_po_readings': extra}
    return domain_text, tax_text, summary, annotate.review


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--fetch', action='store_true')
    parser.add_argument('--extract-nhsa', action='store_true')
    parser.add_argument('--check', action='store_true')
    args = parser.parse_args()
    if args.fetch:
        return fetch()
    if args.extract_nhsa:
        return extract_nhsa()
    domain_text, tax_text, summary, review = render()
    outputs = {OUT_DOMAIN: domain_text, OUT_TAXONOMY: tax_text}
    if args.check:
        for path, text in outputs.items():
            if not path.is_file() or path.read_text(encoding='utf-8') != text:
                raise SystemExit(f'{path.name} is stale; rerun scripts/prepare_domain_lexicon.py')
        print('PASS: domain dictionaries reproduce from the pinned inputs')
        return
    lock = load_lock()
    lock['outputs'] = []
    for path, text in outputs.items():
        path.write_text(text, encoding='utf-8')
        data = text.encode('utf-8')
        lock['outputs'].append({'path': str(path.relative_to(ENGINE)), 'bytes': len(data), 'sha256': sha256(data)})
    lock['summary'] = summary
    LOCK.write_text(json.dumps(lock, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    REVIEW.parent.mkdir(parents=True, exist_ok=True)
    REVIEW.write_text(''.join(f'{d}\t{w}\t{r}\n' for d, w, r in sorted(review)), encoding='utf-8')
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    print('Polyphone review list:', REVIEW, len(review))


if __name__ == '__main__':
    main()
