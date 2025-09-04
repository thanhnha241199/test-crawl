import 'dart:convert';
import 'package:html/dom.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;
import 'fallback_extractors.dart';

// Pre-compiled regex patterns for better performance
class _RegexPatterns {
  static final pricePattern = RegExp(r'[\d,.]+', unicode: true);
  static final currencyPatternVND = RegExp(r'[đ]|VND', caseSensitive: false);
  static final currencyPatternUSD = RegExp(r'[\$]|USD', caseSensitive: false);
  static final currencyPatternEUR = RegExp(r'[€]|EUR', caseSensitive: false);
  static final whitespacePattern = RegExp(r'\s+');
  static final leadingPunctuationPattern = RegExp(r'^[\s]*[\.\,\-][\s]+(?=\w)');
  static final nonNumericPattern = RegExp(r'[^0-9.]');
  static final srcsetPattern = RegExp(r'([^,\s]+)');

  // Shopify patterns
  static final shopifyVariantsPattern = RegExp(
    r'variants"?\s*:\s*(\[[\s\S]*?\])',
    multiLine: true,
  );
  static final shopifyPricePattern = RegExp(
    r'"price":\s*([0-9.]+)',
    caseSensitive: false,
  );
  static final shopifyCurrencyPattern = RegExp(
    r'"price_currency":\s*"([A-Z]{3})"',
    caseSensitive: false,
  );
}

class ProductData {
  String? name;
  String? description;
  Set<String> _images = <String>{};
  String? price;
  String? priceCurrency;
  String? brand;
  final String url;
  Set<String> _tags = <String>{};

  ProductData(this.url);

  List<String> get images => _images.toList();
  List<String> get tags => _tags.toList();

  set images(List<String> value) => _images = value.toSet();
  set tags(List<String> value) => _tags = value.toSet();

  void addImage(String imageUrl) => _images.add(imageUrl);
  void addImages(Iterable<String> imageUrls) => _images.addAll(imageUrls);

  // ✅ Sửa bug: ghi trực tiếp vào _tags (không dùng getter)
  void addTag(String tag) => _tags.add(tag);
  void addTags(Iterable<String> tagList) => _tags.addAll(tagList);

  bool get hasImages => _images.isNotEmpty;
  bool get hasTags => _tags.isNotEmpty;
  Map<String, dynamic> toJson() {
    final imageList = _images.toList();
    final tagList = _tags.toList();
    return {
      'name': name,
      'url': url,
      'image': imageList,
      'brand': brand,
      'price': price,
      'priceCurrency': priceCurrency,
      'site': _extractSiteName(url),
      'description': description,
      'gallery': imageList,
      'tags': tagList,
    };
  }

  String _extractSiteName(String url) {
    try {
      final uri = Uri.parse(url);

      // Get the base components
      final scheme = uri.scheme;
      final host = uri.host;

      if (scheme.isEmpty || host.isEmpty) {
        return '';
      }

      // Build the base URL that's clickable
      var baseUrl = '$scheme://$host';

      // Add port if present
      if (uri.hasPort && uri.port != 80 && uri.port != 443) {
        baseUrl += ':${uri.port}';
      }

      return baseUrl;
    } catch (e) {
      return '';
    }
  }
}

/// Extract brand name from URL (e.g., www.zara.com -> "Zara")
String? _extractBrandFromUrl(String url) {
  try {
    final uri = Uri.parse(url);
    final host = uri.host.toLowerCase();

    if (host.isEmpty) return null;

    // Remove common prefixes
    String domain = host;
    if (domain.startsWith('www.')) {
      domain = domain.substring(4);
    } else if (domain.startsWith('shop.')) {
      domain = domain.substring(5);
    } else if (domain.startsWith('store.')) {
      domain = domain.substring(6);
    } else if (domain.startsWith('m.')) {
      domain = domain.substring(2);
    }

    // Split by dots and get the main domain part
    final parts = domain.split('.');
    if (parts.isEmpty) return null;

    // Get the brand part (usually the first part before TLD)
    String brandName = parts[0];

    // Filter out generic domain names that aren't actual brands
    const genericDomains = {
      'localhost', 'test', 'dev', 'staging', 'demo', 'example', 'sample',
      'shop', 'store', 'ecommerce', 'marketplace', 'mall', 'outlet',
      'amazon', 'ebay', 'etsy', 'aliexpress', 'shopify', // marketplace domains
    };

    if (genericDomains.contains(brandName)) {
      return null;
    }

    // Skip very short names (likely not real brands)
    if (brandName.length < 2) {
      return null;
    }

    // Capitalize first letter and return
    return brandName[0].toUpperCase() + brandName.substring(1);
  } catch (e) {
    return null;
  }
}

/// Hàm chính để phân tích cú pháp HTML và trích xuất thông tin sản phẩm.
///
/// Trả về một Map chứa dữ liệu sản phẩm, hoặc null nếu không tìm thấy
/// các thông tin cần thiết (tên và hình ảnh).
Future<Map<String, dynamic>?> parseProduct(
  String htmlContent,
  String url,
) async {
  final product = ProductData(url);
  final baseUri = Uri.parse(url);

  // --- Lớp 0: Lối tắt Shopify (with smarter detection) ---
  if (_isLikelyShopifyPage(htmlContent, url)) {
    final shopifyData = await _extractShopifyData(htmlContent, url);
    if (shopifyData != null) {
      return shopifyData;
    }
  }

  final document = html_parser.parse(htmlContent);

  // --- Lớp 1: Dữ liệu có cấu trúc ---
  _extractJsonLd(document, product, baseUri);
  _extractMetaTags(document, product, baseUri);

  // --- Lớp 2 & 3: Suy nghiệm & Dữ liệu nhúng ---
  // Chỉ chạy các phương pháp suy nghiệm nếu dữ liệu cốt lõi vẫn còn thiếu.
  if (product.name == null || product.name!.isEmpty) {
    product.name = _extractHeuristicName(document);
  }
  if (product.description == null || product.description!.isEmpty) {
    product.description = _extractHeuristicDescription(document);
  }
  if (product.brand == null || product.brand!.isEmpty) {
    product.brand = _extractHeuristicBrand(document);
    // Fallback: extract brand from URL if still not found
    if (product.brand == null || product.brand!.isEmpty) {
      product.brand = _extractBrandFromUrl(url);
    }
  }
  if (product.price == null || product.price!.isEmpty) {
    _extractHeuristicPrice(document, product);
  }
  if (!product.hasImages) {
    product.addImages(
      _extractHeuristicImages(document, baseUri, product.name ?? ''),
    );
  }
  if (!product.hasTags) {
    product.addTags(
      _extractHeuristicTags(document, baseUri, product.name ?? ''),
    );
  }
  // Cố gắng tìm dữ liệu trong các script nhúng nếu vẫn thiếu
  if (product.name == null || product.price == null || !product.hasImages) {
    _extractEmbeddedJson(document, product, baseUri);
  }

  // --- Lớp bổ sung: Fallback methods for edge cases ---
  if (product.price == null ||
      product.price!.isEmpty ||
      product.priceCurrency == null ||
      product.priceCurrency!.isEmpty) {
    extractMicrodataPrice(document, product);
    extractDataTestPrice(document, product);
  }

  // --- Hoàn thiện và xác thực ---
  _finalizeData(product, baseUri);

  // Yêu cầu phải có tên và ít nhất một hình ảnh
  if (product.name != null && product.name!.isNotEmpty && product.hasImages) {
    return product.toJson();
  }

  return null;
}

/// Check if we have essential data (used for optimization, not validation)
bool _hasCompleteData(ProductData product) {
  return product.name != null &&
      product.name!.isNotEmpty &&
      product.price != null &&
      product.price!.isNotEmpty &&
      product.priceCurrency != null &&
      product.priceCurrency!.isNotEmpty &&
      product.hasImages;
}

/// Smart Shopify detection to avoid unnecessary network calls
bool _isLikelyShopifyPage(String htmlContent, String url) {
  final uri = Uri.parse(url);
  return uri.path.contains('/products/') &&
      (htmlContent.contains('window.Shopify') ||
          htmlContent.contains('shopify-checkout') ||
          htmlContent.contains('"@type":"Product"') ||
          htmlContent.toLowerCase().contains('shopify'));
}

/// Lớp 0: Cố gắng trích xuất dữ liệu từ endpoint .json của Shopify.
Future<Map<String, dynamic>?> _extractShopifyData(
  String htmlContent,
  String url,
) async {
  try {
    final uri = Uri.parse(url);
    final jsonUrl = Uri.parse('${uri.scheme}://${uri.host}${uri.path}.json');

    final response = await http
        .get(
          jsonUrl,
          headers: {
            'User-Agent': 'Mozilla/5.0 (compatible; ProductParser/1.0)',
          },
        )
        .timeout(const Duration(seconds: 5));

    if (response.statusCode == 200) {
      final jsonBody = jsonDecode(response.body);
      if (jsonBody.containsKey('product')) {
        final productJson = jsonBody['product'];

        // --- Price & Currency ---
        String? currency;
        String? price;
        if (productJson.containsKey('variants')) {
          final variants = productJson['variants'];
          if (variants is List && variants.isNotEmpty) {
            final firstVariant = variants.first;
            if (firstVariant is Map) {
              price = firstVariant['price']?.toString();
              currency =
                  firstVariant['currency']?.toString() ??
                  firstVariant['price_currency']?.toString();
            }
          }
        }

        // --- Images ---
        final images =
            (productJson['images'] as List?)
                ?.map<String>((img) => img['src'] as String)
                .toList() ??
            <String>[];

        // --- Tags ---
        final tags = <String>{};

        // Helper để normalize tag
        String normalizeTag(String raw) {
          return raw.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '_');
        }

        // Shopify "tags" field (comma separated string)
        if (productJson['tags'] != null &&
            productJson['tags'].toString().isNotEmpty) {
          final rawTags = productJson['tags'].toString().split(',');
          for (final raw in rawTags) {
            final cleaned = normalizeTag(raw);
            if (cleaned.isNotEmpty) tags.add(cleaned);
          }
        }

        // Shopify "product_type"
        if (productJson['product_type'] != null &&
            productJson['product_type'].toString().isNotEmpty) {
          tags.add(normalizeTag(productJson['product_type'].toString()));
        }

        // Shopify "vendor" (brand)
        if (productJson['vendor'] != null &&
            productJson['vendor'].toString().isNotEmpty) {
          tags.add(normalizeTag(productJson['vendor'].toString()));
        }

        // Shopify "options" field (e.g. Color, Size, Material)
        if (productJson['options'] is List) {
          for (final opt in productJson['options']) {
            if (opt is Map &&
                opt.containsKey('values') &&
                opt['values'] is List) {
              for (final v in opt['values']) {
                final cleaned = normalizeTag(v.toString());
                if (cleaned.isNotEmpty) tags.add(cleaned);
              }
            }
          }
        }

        return {
          'name': productJson['title'],
          'url': url,
          'image': images,
          'brand': productJson['vendor'] as String?,
          'price': price,
          'priceCurrency': currency,
          'site': uri.origin,
          'description': productJson['body_html'],
          'gallery': images,
          'tags': tags.toList(),
        };
      }
    }
  } catch (e) {
    // ignore error, fallback to other extractors
  }
  return null;
}

/// Helper: lấy tag từ mọi loại value (String, Map, List)
List<String> _extractTagValues(String field, dynamic value) {
  final List<String> tags = [];

  if (value is Map) {
    if (value['name'] != null) {
      tags.addAll(_normalizeTag(value['name'].toString()));
    } else if (value['@id'] != null) {
      tags.addAll(_normalizeTag(value['@id'].toString()));
    }
  } else {
    tags.addAll(_normalizeTag(value.toString()));
  }

  return tags.where((t) => t.isNotEmpty).toList();
}

/// Chuẩn hóa tag: lowercase, thay space = "_", loại bỏ tag không hợp lệ
List<String> _normalizeTag(String raw) {
  if (raw.isEmpty) return [];

  final lower = raw.toLowerCase().trim();

  // bỏ tag toàn số
  if (_isNumericOnly(lower)) return [];

  // bỏ size chữ cơ bản
  const blockedSizes = {
    'n',
    's',
    'm',
    'l',
    'xl',
    'xxl',
    'xxxl',
    'xs',
    'xxs',
    'one size',
    'onesize',
    'free size',
    'freesize',
  };
  if (blockedSizes.contains(lower)) return [];

  // tách chuỗi theo các ký tự đặc biệt
  final separators = RegExp(r'[_:\-;/<>]');
  final parts = lower.split(separators);

  return parts
      .map((p) => p.trim().replaceAll(RegExp(r'\s+'), '_'))
      .where((p) => p.isNotEmpty && !_isNumericOnly(p))
      .toList();
}

/// helper: kiểm tra chuỗi có toàn số không
bool _isNumericOnly(String s) {
  return RegExp(r'^\d+$').hasMatch(s.trim());
}

/// Lớp 1: Trích xuất dữ liệu từ các thẻ script JSON-LD.
void _extractJsonLd(Document document, ProductData product, Uri baseUri) {
  final scripts = document.querySelectorAll(
    'script[type="application/ld+json"]',
  );
  for (final script in scripts) {
    final text = script.text.trim();
    if (text.isEmpty) continue;

    try {
      final jsonContent = jsonDecode(text);
      _parseJsonLdObject(jsonContent, product);

      // Continue processing - don't skip fallback methods
    } catch (e) {
      // Bỏ qua JSON không hợp lệ
    }
  }
}

/// Danh sách chuẩn
const availableCategories = {
  "women's fashion",
  "men's fashion",
  "home",
  "beauty",
  "jewelry",
  "wellness",
  "kitchen & dining",
  "art & design",
  "kids",
  "tech",
};

const availableTags = {
  "abstract",
  "accent lighting",
  "adapters",
  "adaptogens",
  "analog",
  "anoraks",
  "architecture",
  "area rugs",
  "armchairs",
  "backpacks",
  "bakeware",
  "baking",
  "balls",
  "baskets",
  "bath mats",
  "bathrobes",
  "beanies",
  "bed frames",
  "bed skirts",
  "belt bags",
  "belts",
  "benches",
  "berets",
  "bikinis",
  "bins",
  "blankets",
  "blazers",
  "blenders",
  "blouses",
  "blue light glasses",
  "blushes",
  "board books",
  "body lotion",
  "body wash",
  "bodysuits",
  "bolster beds",
  "bomber jackets",
  "bookcases",
  "boots",
  "bowls",
  "bracelets",
  "bralettes",
  "bras",
  "brushes",
  "button down shirts",
  "cabinets",
  "caftans",
  "camisoles",
  "candleholders",
  "candles",
  "capes",
  "car seats",
  "carafes",
  "cards",
  "carriers",
  "carry-ons",
  "ceiling lights",
  "chairs",
  "champagne flutes",
  "chandeliers",
  "changing tables",
  "checked bags",
  "cheese boards",
  "chew toys",
  "cleansers",
  "cloaks",
  "clocks",
  "closet systems",
  "clutches",
  "coat racks",
  "coats",
  "coffee makers",
  "coffee table books",
  "coffee tables",
  "collars",
  "comforters",
  "concealers",
  "conditioners",
  "consoles",
  "cookware",
  "couches",
  "cover-ups",
  "cribs",
  "cross-trainers",
  "crossbody bags",
  "curling irons",
  "curtains",
  "cushions",
  "cutlery",
  "cutlery sets",
  "cutting boards",
  "daybeds",
  "denim jackets",
  "design theory",
  "desk chairs",
  "desk lamps",
  "desk organizers",
  "desks",
  "diffusers",
  "digital",
  "dining chairs",
  "dining sets",
  "dining tables",
  "doormats",
  "dressers",
  "dry food",
  "duffels",
  "dusters",
  "dutch ovens",
  "duvet covers",
  "early readers",
  "earrings",
  "educational",
  "entry tables",
  "euro shams",
  "eye creams",
  "eyeshadows",
  "face masks",
  "facial rollers",
  "filing cabinets",
  "fire pits",
  "flats",
  "flatware",
  "flatweave rugs",
  "floor lamps",
  "foam rollers",
  "foundations",
  "frying pans",
  "garlands",
  "glasses",
  "gloves",
  "greens",
  "grills",
  "gua sha",
  "gym bags",
  "hair dryers",
  "hair masks",
  "hammocks",
  "hampers",
  "hats",
  "headboards",
  "heels",
  "high chairs",
  "hoodies",
  "hooks",
  "interactive toys",
  "jackets",
  "jeans",
  "jewelry organizers",
  "joggers",
  "journals",
  "juicers",
  "key bowls",
  "kimonos",
  "lanterns",
  "leashes",
  "led masks",
  "leggings",
  "line drawings",
  "lipsticks",
  "loafers",
  "locks",
  "lounge chairs",
  "lounge sets",
  "mascaras",
  "mattress toppers",
  "maxi dresses",
  "meditation aids",
  "melatonin",
  "midi dresses",
  "mini bottles",
  "mini dresses",
  "mirrors",
  "mobiles",
  "moisturizers",
  "monitor stands",
  "mugs",
  "mules",
  "nail clippers",
  "napkins",
  "natural fiber rugs",
  "neck ties",
  "necklaces",
  "nightgowns",
  "nightstands",
  "notebooks",
  "one-pieces",
  "onesies",
  "original paintings",
  "orthopedic beds",
  "outdoor rugs",
  "outdoor seating",
  "outdoor tables",
  "overcoats",
  "oxfords",
  "packing cubes",
  "pajamas",
  "pants",
  "parkas",
  "passport holders",
  "pasta",
  "patterned rugs",
  "peacoats",
  "peelers",
  "pendant lights",
  "pens",
  "perfumes",
  "photography",
  "picture books",
  "picture frames",
  "pillow beds",
  "pillowcases",
  "pillows",
  "pitchers",
  "planners",
  "planters",
  "plates",
  "plush toys",
  "ponchos",
  "posters",
  "probiotics",
  "puffer jackets",
  "purses",
  "puzzles",
  "quick meals",
  "quilts",
  "rash guards",
  "reading glasses",
  "regional",
  "resistance bands",
  "rings",
  "robe coats",
  "robes",
  "roll-ons",
  "room sprays",
  "ropes",
  "round rugs",
  "runner rugs",
  "runners",
  "running shoes",
  "salad servers",
  "sandals",
  "saucepans",
  "sauces",
  "scarves",
  "scrubs",
  "sculptures",
  "sectionals",
  "serums",
  "serving bowls",
  "serving platters",
  "serving utensils",
  "shackets",
  "shag rugs",
  "shampoos",
  "shapewear",
  "sheets",
  "shelves",
  "shelving",
  "shirts",
  "shoe racks",
  "shorts",
  "shower curtains",
  "side tables",
  "silk scarves",
  "skirts",
  "sleep masks",
  "slides",
  "slip dresses",
  "slips",
  "smartwatches",
  "sneakers",
  "soap dispensers",
  "socks",
  "sofas",
  "solid rugs",
  "spatulas",
  "spf",
  "spices",
  "sports bras",
  "sprays",
  "stools",
  "storage caddies",
  "storage jars",
  "storage units",
  "string lights",
  "strollers",
  "sun hats",
  "sunglasses",
  "sweat towels",
  "sweaters",
  "sweatpants",
  "sweatshirts",
  "t-shirts",
  "table lamps",
  "table settings",
  "tablecloths",
  "tables",
  "tank tops",
  "tanks",
  "tapestries",
  "task lamps",
  "tea sets",
  "tech organizers",
  "therapy tools",
  "throws",
  "ties",
  "toasters",
  "toiletry bags",
  "tongs",
  "toothbrush holders",
  "totes",
  "towels",
  "toy storage",
  "travel pillows",
  "trays",
  "treats",
  "trench coats",
  "trousers",
  "typography",
  "umbrella stands",
  "umbrellas",
  "underwear",
  "utensils",
  "vases",
  "vegan",
  "vests",
  "vintage rugs",
  "vitamins",
  "wall art",
  "wall sconces",
  "water bottles",
  "weekenders",
  "weighted blankets",
  "weights",
  "wet food",
  "whisks",
  "wine glasses",
  "wooden toys",
  "wool rugs",
  "wool scarves",
  "wraps",
  "yoga mats",
};

/// Màu, material, style sẽ detect từ HTML (tối đa 2 mỗi loại).
/// Ở đây mình assume bạn đã có hàm detect riêng → chỉ normalize và add vào.

/// Hàm parse JSON-LD
void _parseJsonLdObject(dynamic jsonObj, ProductData product) {
  if (jsonObj is! Map) {
    if (jsonObj is List) {
      for (final item in jsonObj) {
        _parseJsonLdObject(item, product);
      }
    }
    return;
  }

  final type = jsonObj['@type'];
  final isProduct =
      (type is String &&
          (type.contains('Product') || type.contains('Thing'))) ||
      (type is List && type.any((t) => t.toString().contains('Product')));

  if (isProduct) {
    // ✅ Name
    product.name ??= jsonObj['name'] as String?;

    // ✅ Description
    final jsonDesc = jsonObj['description'] as String?;
    if (product.description == null &&
        jsonDesc != null &&
        jsonDesc.trim().isNotEmpty) {
      product.description = jsonDesc;
    }

    // ✅ Brand
    if (product.brand == null && jsonObj.containsKey('brand')) {
      final brand = jsonObj['brand'];
      if (brand is String) {
        product.brand = brand;
      } else if (brand is Map) {
        product.brand = brand['name'] as String? ?? brand['@name'] as String?;
      }
    }

    // ✅ Category
    if (product.tags.length < 1 && jsonObj.containsKey('category')) {
      final rawCat = jsonObj['category'].toString().toLowerCase();
      for (final cat in availableCategories) {
        if (rawCat.contains(cat.toLowerCase())) {
          product.addTags(_normalizeTag(cat));
          break;
        }
      }
    }

    // ✅ Tags (tối đa 10, lọc hợp lệ)
    if (jsonObj.containsKey('keywords')) {
      final rawTags = jsonObj['keywords'];
      final List<String> detected = [];
      if (rawTags is String) {
        detected.addAll(rawTags.split(','));
      } else if (rawTags is List) {
        detected.addAll(rawTags.map((e) => e.toString()));
      }
      for (final t in detected) {
        if (product.tags.length >= 11) break; // 1 category + 10 tags
        if (availableTags.contains(t.trim().toLowerCase())) {
          product.addTags(_normalizeTag(t));
        }
      }
    }

    // ✅ Price & Currency
    if ((product.price == null || product.priceCurrency == null) &&
        jsonObj.containsKey('offers')) {
      final offers = jsonObj['offers'];
      if (offers is List && offers.isNotEmpty) {
        final offer = offers.first;
        if (offer is Map) {
          product.price ??= offer['price']?.toString();
          product.priceCurrency ??= offer['priceCurrency'] as String?;
        }
      } else if (offers is Map) {
        product.price ??= offers['price']?.toString();
        product.priceCurrency ??= offers['priceCurrency'] as String?;
      }
    }

    // ✅ Images
    if (!product.hasImages && jsonObj.containsKey('image')) {
      final imageField = jsonObj['image'];
      if (imageField is String) {
        product.addImage(imageField);
      } else if (imageField is List) {
        for (final item in imageField) {
          if (item is String) {
            product.addImage(item);
          } else if (item is Map &&
              item.containsKey('url') &&
              item['url'] is String) {
            product.addImage(item['url']);
          }
        }
      }
    }
  }

  // Recursive
  for (final value in jsonObj.values) {
    _parseJsonLdObject(value, product);
  }
}

void _extractMetaTags(Document document, ProductData product, Uri baseUri) {
  // Full available categories
  final availableCategories = [
    "Women's Fashion",
    "Men's Fashion",
    'Home',
    'Beauty',
    'Jewelry',
    'Wellness',
    'Kitchen & Dining',
    'Art & Design',
    'Kids',
    'Tech',
  ];

  // Full available tags (convert to lowercase)
  final availableTags = [
    'Abstract',
    'Accent Lighting',
    'Adapters',
    'Adaptogens',
    'Analog',
    'Anoraks',
    'Architecture',
    'Area Rugs',
    'Armchairs',
    'Backpacks',
    'Bakeware',
    'Baking',
    'Balls',
    'Baskets',
    'Bath Mats',
    'Bathrobes',
    'Beanies',
    'Bed Frames',
    'Bed Skirts',
    'Belt Bags',
    'Belts',
    'Benches',
    'Berets',
    'Bikinis',
    'Bins',
    'Blankets',
    'Blazers',
    'Blenders',
    'Blouses',
    'Blue Light Glasses',
    'Blushes',
    'Board Books',
    'Body Lotion',
    'Body Wash',
    'Bodysuits',
    'Bolster Beds',
    'Bomber Jackets',
    'Bookcases',
    'Boots',
    'Bowls',
    'Bracelets',
    'Bralettes',
    'Bras',
    'Brushes',
    'Button Down Shirts',
    'Cabinets',
    'Caftans',
    'Camisoles',
    'Candleholders',
    'Candles',
    'Capes',
    'Car Seats',
    'Carafes',
    'Cards',
    'Carriers',
    'Carry-Ons',
    'Ceiling Lights',
    'Chairs',
    'Champagne Flutes',
    'Chandeliers',
    'Changing Tables',
    'Checked Bags',
    'Cheese Boards',
    'Chew Toys',
    'Cleansers',
    'Cloaks',
    'Clocks',
    'Closet Systems',
    'Clutches',
    'Coat Racks',
    'Coats',
    'Coffee Makers',
    'Coffee Table Books',
    'Coffee Tables',
    'Collars',
    'Comforters',
    'Concealers',
    'Conditioners',
    'Consoles',
    'Cookware',
    'Couches',
    'Cover-Ups',
    'Cribs',
    'Cross-Trainers',
    'Crossbody Bags',
    'Curling Irons',
    'Curtains',
    'Cushions',
    'Cutlery',
    'Cutlery Sets',
    'Cutting Boards',
    'Daybeds',
    'Denim Jackets',
    'Design Theory',
    'Desk Chairs',
    'Desk Lamps',
    'Desk Organizers',
    'Desks',
    'Diffusers',
    'Digital',
    'Dining Chairs',
    'Dining Sets',
    'Dining Tables',
    'Doormats',
    'Dressers',
    'Dry Food',
    'Duffels',
    'Dusters',
    'Dutch Ovens',
    'Duvet Covers',
    'Early Readers',
    'Earrings',
    'Educational',
    'Entry Tables',
    'Euro Shams',
    'Eye Creams',
    'Eyeshadows',
    'Face Masks',
    'Facial Rollers',
    'Filing Cabinets',
    'Fire Pits',
    'Flats',
    'Flatware',
    'Flatweave Rugs',
    'Floor Lamps',
    'Foam Rollers',
    'Foundations',
    'Frying Pans',
    'Garlands',
    'Glasses',
    'Gloves',
    'Greens',
    'Grills',
    'Gua Sha',
    'Gym Bags',
    'Hair Dryers',
    'Hair Masks',
    'Hammocks',
    'Hampers',
    'Hats',
    'Headboards',
    'Heels',
    'High Chairs',
    'Hoodies',
    'Hooks',
    'Interactive Toys',
    'Jackets',
    'Jeans',
    'Jewelry Organizers',
    'Joggers',
    'Journals',
    'Juicers',
    'Key Bowls',
    'Kimonos',
    'Lanterns',
    'Leashes',
    'Led Masks',
    'Leggings',
    'Line Drawings',
    'Lipsticks',
    'Loafers',
    'Locks',
    'Lounge Chairs',
    'Lounge Sets',
    'Mascaras',
    'Mattress Toppers',
    'Maxi Dresses',
    'Meditation Aids',
    'Melatonin',
    'Midi Dresses',
    'Mini Bottles',
    'Mini Dresses',
    'Mirrors',
    'Mobiles',
    'Moisturizers',
    'Monitor Stands',
    'Mugs',
    'Mules',
    'Nail Clippers',
    'Napkins',
    'Natural Fiber Rugs',
    'Neck Ties',
    'Necklaces',
    'Nightgowns',
    'Nightstands',
    'Notebooks',
    'One-Pieces',
    'Onesies',
    'Original Paintings',
    'Orthopedic Beds',
    'Outdoor Rugs',
    'Outdoor Seating',
    'Outdoor Tables',
    'Overcoats',
    'Oxfords',
    'Packing Cubes',
    'Pajamas',
    'Pants',
    'Parkas',
    'Passport Holders',
    'Pasta',
    'Patterned Rugs',
    'Peacoats',
    'Peelers',
    'Pendant Lights',
    'Pens',
    'Perfumes',
    'Photography',
    'Picture Books',
    'Picture Frames',
    'Pillow Beds',
    'Pillowcases',
    'Pillows',
    'Pitchers',
    'Planners',
    'Planters',
    'Plates',
    'Plush Toys',
    'Ponchos',
    'Posters',
    'Probiotics',
    'Puffer Jackets',
    'Purses',
    'Puzzles',
    'Quick Meals',
    'Quilts',
    'Rash Guards',
    'Reading Glasses',
    'Regional',
    'Resistance Bands',
    'Rings',
    'Robe Coats',
    'Robes',
    'Roll-Ons',
    'Room Sprays',
    'Ropes',
    'Round Rugs',
    'Runner Rugs',
    'Runners',
    'Running Shoes',
    'Salad Servers',
    'Sandals',
    'Saucepans',
    'Sauces',
    'Scarves',
    'Scrubs',
    'Sculptures',
    'Sectionals',
    'Serums',
    'Serving Bowls',
    'Serving Platters',
    'Serving Utensils',
    'Shackets',
    'Shag Rugs',
    'Shampoos',
    'Shapewear',
    'Sheets',
    'Shelves',
    'Shelving',
    'Shirts',
    'Shoe Racks',
    'Shorts',
    'Shower Curtains',
    'Side Tables',
    'Silk Scarves',
    'Skirts',
    'Sleep Masks',
    'Slides',
    'Slip Dresses',
    'Slips',
    'Smartwatches',
    'Sneakers',
    'Soap Dispensers',
    'Socks',
    'Sofas',
    'Solid Rugs',
    'Spatulas',
    'Spf',
    'Spices',
    'Sports Bras',
    'Sprays',
    'Stools',
    'Storage Caddies',
    'Storage Jars',
    'Storage Units',
    'String Lights',
    'Strollers',
    'Sun Hats',
    'Sunglasses',
    'Sweat Towels',
    'Sweaters',
    'Sweatpants',
    'Sweatshirts',
    'T-Shirts',
    'Table Lamps',
    'Table Settings',
    'Tablecloths',
    'Tables',
    'Tank Tops',
    'Tanks',
    'Tapestries',
    'Task Lamps',
    'Tea Sets',
    'Tech Organizers',
    'Therapy Tools',
    'Throws',
    'Ties',
    'Toasters',
    'Toiletry Bags',
    'Tongs',
    'Toothbrush Holders',
    'Totes',
    'Towels',
    'Toy Storage',
    'Travel Pillows',
    'Trays',
    'Treats',
    'Trench Coats',
    'Trousers',
    'Typography',
    'Umbrella Stands',
    'Umbrellas',
    'Underwear',
    'Utensils',
    'Vases',
    'Vegan',
    'Vests',
    'Vintage Rugs',
    'Vitamins',
    'Wall Art',
    'Wall Sconces',
    'Water Bottles',
    'Weekenders',
    'Weighted Blankets',
    'Weights',
    'Wet Food',
    'Whisks',
    'Wine Glasses',
    'Wooden Toys',
    'Wool Rugs',
    'Wool Scarves',
    'Wraps',
    'Yoga Mats',
  ].map((e) => e.toLowerCase()).toList();

  // Helper function
  String? getMetaContent(String property) {
    return document
            .querySelector('meta[property="$property"]')
            ?.attributes['content'] ??
        document.querySelector('meta[name="$property"]')?.attributes['content'];
  }

  product.name ??=
      getMetaContent('og:title') ?? getMetaContent('twitter:title');
  product.description ??=
      getMetaContent('og:description') ??
      getMetaContent('twitter:description') ??
      getMetaContent('description');
  product.brand ??=
      getMetaContent('og:brand') ??
      getMetaContent('product:brand') ??
      getMetaContent('twitter:data1') ??
      getMetaContent('brand');

  // Category: chọn 1
  final contentCategory = getMetaContent('category')?.toLowerCase() ?? '';
  for (final cat in availableCategories) {
    if (contentCategory.contains(cat.toLowerCase())) {
      product.addTag(cat.toLowerCase());
      break;
    }
  }

  // Tags: tối đa 10
  final keywords = getMetaContent('keywords');
  if (keywords != null && keywords.isNotEmpty) {
    for (final kw in keywords.split(',').map((e) => e.trim().toLowerCase())) {
      if (kw.isNotEmpty &&
          product.tags.length < 11 &&
          availableTags.contains(kw)) {
        product.addTag(kw);
      }
    }
  }

  // Color, Material, Style (tối đa 2 mỗi loại)
  void addUnique(List<String> list, String value, int maxCount) {
    if (value.isEmpty) return;
    if (!list.contains(value) && list.length < maxCount) list.add(value);
  }

  final colors = <String>[];
  final materials = <String>[];
  final styles = <String>[];

  final metaColors =
      getMetaContent('product:color') ?? getMetaContent('og:color');
  if (metaColors != null) {
    for (final c in metaColors.split(',').map((e) => e.trim().toLowerCase())) {
      addUnique(colors, c, 2);
    }
  }

  final metaMaterials =
      getMetaContent('product:material') ?? getMetaContent('og:material');
  if (metaMaterials != null) {
    for (final m
        in metaMaterials.split(',').map((e) => e.trim().toLowerCase())) {
      addUnique(materials, m, 2);
    }
  }

  final metaStyles =
      getMetaContent('product:style') ?? getMetaContent('og:style');
  if (metaStyles != null) {
    for (final s in metaStyles.split(',').map((e) => e.trim().toLowerCase())) {
      addUnique(styles, s, 2);
    }
  }

  product.tags.addAll(colors);
  product.tags.addAll(materials);
  product.tags.addAll(styles);

  // Price & Currency
  if (product.price == null || product.price!.isEmpty) {
    final productPrice =
        getMetaContent('product:price:amount') ??
        getMetaContent('wanelo:product:price');
    if (productPrice != null && productPrice.isNotEmpty) {
      product.price = productPrice
          .replaceAll(RegExp(r'[^\d.,]'), '')
          .replaceAll(',', '.');
    }
  }

  if (product.priceCurrency == null || product.priceCurrency!.isEmpty) {
    final productCurrency =
        getMetaContent('product:price:currency') ??
        getMetaContent('wanelo:product:price:currency');
    if (productCurrency != null && productCurrency.isNotEmpty) {
      product.priceCurrency = productCurrency.toUpperCase();
    }
  }

  // Images
  final ogImage = getMetaContent('og:image');
  if (ogImage != null) product.addImage(ogImage);
  final twitterImage = getMetaContent('twitter:image');
  if (twitterImage != null) product.addImage(twitterImage);

  // Loại bỏ trùng lặp
  product.tags = product.tags.toSet().toList();
}

/// Lớp 2: Suy nghiệm tên sản phẩm từ các thẻ HTML phổ biến.
String? _extractHeuristicName(Document document) {
  return document.querySelector('h1')?.text.trim() ??
      document.querySelector('title')?.text.trim();
}

/// Lớp 2: Suy nghiệm mô tả sản phẩm.
String? _extractHeuristicDescription(Document document) {
  return document
          .querySelector('meta[name="description"]')
          ?.attributes['content'] ??
      document.querySelector('[class*="description"]')?.text.trim() ??
      document.querySelector('[id*="description"]')?.text.trim();
}

/// Lớp 2: Suy nghiệm thương hiệu sản phẩm.
String? _extractHeuristicBrand(Document document) {
  // Try various selectors for brand information
  final brandSelectors = [
    '[class*="brand"]',
    '[id*="brand"]',
    '[data-brand]',
    '.product-brand',
    '.brand-name',
    '[class*="manufacturer"]',
    '[id*="manufacturer"]',
    '[itemprop="brand"]',
    '[class*="vendor"]',
    '[id*="vendor"]',
  ];

  for (final selector in brandSelectors) {
    final element = document.querySelector(selector);
    if (element != null) {
      var brandText = element.text.trim();
      // Get data-brand attribute if available
      brandText = element.attributes['data-brand'] ?? brandText;

      if (brandText.isNotEmpty && brandText.length < 100) {
        // Reasonable brand name length
        return brandText;
      }
    }
  }

  // Try to extract from breadcrumbs (often contains brand)
  final breadcrumbs = document.querySelectorAll(
    '[class*="breadcrumb"] a, [class*="breadcrumb"] span',
  );
  if (breadcrumbs.length >= 2) {
    // Often the second item in breadcrumbs is the brand
    final potentialBrand = breadcrumbs[1].text.trim();
    if (potentialBrand.isNotEmpty && potentialBrand.length < 50) {
      return potentialBrand;
    }
  }

  // Try to extract from product title patterns like "Brand - Product Name"
  final titleElement = document.querySelector('title');
  if (titleElement != null) {
    final title = titleElement.text;
    final dashMatch = RegExp(r'^([^-\|]+)[-\|]').firstMatch(title);
    if (dashMatch != null) {
      final potentialBrand = dashMatch.group(1)?.trim();
      if (potentialBrand != null &&
          potentialBrand.length < 50 &&
          potentialBrand.split(' ').length <= 3) {
        return potentialBrand;
      }
    }
  }

  return null;
}

/// Lớp 2: Suy nghiệm giá sản phẩm.
void _extractHeuristicPrice(Document document, ProductData product) {
  final priceSelectors = [
    '[class*="price"]',
    '[id*="price"]',
    '[class*="amount"]',
    '[id*="amount"]',
    '.product-price',
    '.sale-price',
  ];

  for (final selector in priceSelectors) {
    final element = document.querySelector(selector);
    if (element != null) {
      final priceText = element.text;
      if (priceText.length > 100) continue; // Skip overly long text

      final priceMatch = _RegexPatterns.pricePattern.firstMatch(priceText);
      if (priceMatch != null) {
        product.price = priceMatch.group(0)?.replaceAll(',', '');

        // Fast currency detection using pre-compiled patterns
        if (_RegexPatterns.currencyPatternVND.hasMatch(priceText)) {
          product.priceCurrency = 'VND';
        } else if (_RegexPatterns.currencyPatternUSD.hasMatch(priceText)) {
          product.priceCurrency = 'USD';
        } else if (_RegexPatterns.currencyPatternEUR.hasMatch(priceText)) {
          product.priceCurrency = 'EUR';
        }
        return; // Early return when price found
      }
    }
  }
}

List<String> _extractHeuristicTags(
  Document document,
  Uri baseUri,
  String productName,
) {
  // ----------------------------
  // 1) Gather raw text (name + JSON-LD Product)
  // ----------------------------
  final ldJsonScripts = document.querySelectorAll(
    'script[type="application/ld+json"]',
  );
  String ldJsonText = '';
  for (final s in ldJsonScripts) {
    final t = s.text.trim();
    if (t.contains('"@type"') &&
        RegExp(r'"\@type"\s*:\s*"Product"', caseSensitive: false).hasMatch(t)) {
      ldJsonText = t;
      break;
    }
  }

  // Optional: include some meta fields if present
  String extraMeta = '';
  String? _meta(String name) =>
      document.querySelector('meta[name="$name"]')?.attributes['content'] ??
      document.querySelector('meta[property="$name"]')?.attributes['content'];
  for (final k in [
    'og:title',
    'twitter:title',
    'description',
    'og:description',
  ]) {
    final v = _meta(k);
    if (v != null && v.trim().isNotEmpty) extraMeta += ' $v';
  }

  final raw = (productName + ' ' + ldJsonText + ' ' + extraMeta).toLowerCase();

  // Helper to test whole-phrase presence with word boundaries between words
  bool _hasPhrase(String phrase) {
    final p = phrase.toLowerCase().trim().replaceAll(RegExp(r'\s+'), r'\\s+');
    final r = RegExp(
      r'(?<![a-z0-9])' + p + r'(?![a-z0-9])',
      caseSensitive: false,
    );
    return r.hasMatch(raw);
  }

  // ----------------------------
  // 2) Dictionaries
  // ----------------------------

  // Allowed top-level categories (choose up to 1)
  const categoriesAllowed = <String>{
    "Women's Fashion",
    "Men's Fashion",
    "Home",
    "Beauty",
    "Jewelry",
    "Wellness",
    "Kitchen & Dining",
    "Art & Design",
    "Kids",
    "Tech",
  };

  // Allowed tags (exact list from spec)
  const allowedTags = <String>{
    "Abstract",
    "Accent Lighting",
    "Adapters",
    "Adaptogens",
    "Analog",
    "Anoraks",
    "Architecture",
    "Area Rugs",
    "Armchairs",
    "Backpacks",
    "Bakeware",
    "Baking",
    "Balls",
    "Baskets",
    "Bath Mats",
    "Bathrobes",
    "Beanies",
    "Bed Frames",
    "Bed Skirts",
    "Belt Bags",
    "Belts",
    "Benches",
    "Berets",
    "Bikinis",
    "Bins",
    "Blankets",
    "Blazers",
    "Blenders",
    "Blouses",
    "Blue Light Glasses",
    "Blushes",
    "Board Books",
    "Body Lotion",
    "Body Wash",
    "Bodysuits",
    "Bolster Beds",
    "Bomber Jackets",
    "Bookcases",
    "Boots",
    "Bowls",
    "Bracelets",
    "Bralettes",
    "Bras",
    "Brushes",
    "Button Down Shirts",
    "Cabinets",
    "Caftans",
    "Camisoles",
    "Candleholders",
    "Candles",
    "Capes",
    "Car Seats",
    "Carafes",
    "Cards",
    "Carriers",
    "Carry-Ons",
    "Ceiling Lights",
    "Chairs",
    "Champagne Flutes",
    "Chandeliers",
    "Changing Tables",
    "Checked Bags",
    "Cheese Boards",
    "Chew Toys",
    "Cleansers",
    "Cloaks",
    "Clocks",
    "Closet Systems",
    "Clutches",
    "Coat Racks",
    "Coats",
    "Coffee Makers",
    "Coffee Table Books",
    "Coffee Tables",
    "Collars",
    "Comforters",
    "Concealers",
    "Conditioners",
    "Consoles",
    "Cookware",
    "Couches",
    "Cover-Ups",
    "Cribs",
    "Cross-Trainers",
    "Crossbody Bags",
    "Curling Irons",
    "Curtains",
    "Cushions",
    "Cutlery",
    "Cutlery Sets",
    "Cutting Boards",
    "Daybeds",
    "Denim Jackets",
    "Design Theory",
    "Desk Chairs",
    "Desk Lamps",
    "Desk Organizers",
    "Desks",
    "Diffusers",
    "Digital",
    "Dining Chairs",
    "Dining Sets",
    "Dining Tables",
    "Doormats",
    "Dressers",
    "Dry Food",
    "Duffels",
    "Dusters",
    "Dutch Ovens",
    "Duvet Covers",
    "Early Readers",
    "Earrings",
    "Educational",
    "Entry Tables",
    "Euro Shams",
    "Eye Creams",
    "Eyeshadows",
    "Face Masks",
    "Facial Rollers",
    "Filing Cabinets",
    "Fire Pits",
    "Flats",
    "Flatware",
    "Flatweave Rugs",
    "Floor Lamps",
    "Foam Rollers",
    "Foundations",
    "Frying Pans",
    "Garlands",
    "Glasses",
    "Gloves",
    "Greens",
    "Grills",
    "Gua Sha",
    "Gym Bags",
    "Hair Dryers",
    "Hair Masks",
    "Hammocks",
    "Hampers",
    "Hats",
    "Headboards",
    "Heels",
    "High Chairs",
    "Hoodies",
    "Hooks",
    "Interactive Toys",
    "Jackets",
    "Jeans",
    "Jewelry Organizers",
    "Joggers",
    "Journals",
    "Juicers",
    "Key Bowls",
    "Kimonos",
    "Lanterns",
    "Leashes",
    "Led Masks",
    "Leggings",
    "Line Drawings",
    "Lipsticks",
    "Loafers",
    "Locks",
    "Lounge Chairs",
    "Lounge Sets",
    "Mascaras",
    "Mattress Toppers",
    "Maxi Dresses",
    "Meditation Aids",
    "Melatonin",
    "Midi Dresses",
    "Mini Bottles",
    "Mini Dresses",
    "Mirrors",
    "Mobiles",
    "Moisturizers",
    "Monitor Stands",
    "Mugs",
    "Mules",
    "Nail Clippers",
    "Napkins",
    "Natural Fiber Rugs",
    "Neck Ties",
    "Necklaces",
    "Nightgowns",
    "Nightstands",
    "Notebooks",
    "One-Pieces",
    "Onesies",
    "Original Paintings",
    "Orthopedic Beds",
    "Outdoor Rugs",
    "Outdoor Seating",
    "Outdoor Tables",
    "Overcoats",
    "Oxfords",
    "Packing Cubes",
    "Pajamas",
    "Pants",
    "Parkas",
    "Passport Holders",
    "Pasta",
    "Patterned Rugs",
    "Peacoats",
    "Peelers",
    "Pendant Lights",
    "Pens",
    "Perfumes",
    "Photography",
    "Picture Books",
    "Picture Frames",
    "Pillow Beds",
    "Pillowcases",
    "Pillows",
    "Pitchers",
    "Planners",
    "Planters",
    "Plates",
    "Plush Toys",
    "Ponchos",
    "Posters",
    "Probiotics",
    "Puffer Jackets",
    "Purses",
    "Puzzles",
    "Quick Meals",
    "Quilts",
    "Rash Guards",
    "Reading Glasses",
    "Regional",
    "Resistance Bands",
    "Rings",
    "Robe Coats",
    "Robes",
    "Roll-Ons",
    "Room Sprays",
    "Ropes",
    "Round Rugs",
    "Runner Rugs",
    "Runners",
    "Running Shoes",
    "Salad Servers",
    "Sandals",
    "Saucepans",
    "Sauces",
    "Scarves",
    "Scrubs",
    "Sculptures",
    "Sectionals",
    "Serums",
    "Serving Bowls",
    "Serving Platters",
    "Serving Utensils",
    "Shackets",
    "Shag Rugs",
    "Shampoos",
    "Shapewear",
    "Sheets",
    "Shelves",
    "Shelving",
    "Shirts",
    "Shoe Racks",
    "Shorts",
    "Shower Curtains",
    "Side Tables",
    "Silk Scarves",
    "Skirts",
    "Sleep Masks",
    "Slides",
    "Slip Dresses",
    "Slips",
    "Smartwatches",
    "Sneakers",
    "Soap Dispensers",
    "Socks",
    "Sofas",
    "Solid Rugs",
    "Spatulas",
    "Spf",
    "Spices",
    "Sports Bras",
    "Sprays",
    "Stools",
    "Storage Caddies",
    "Storage Jars",
    "Storage Units",
    "String Lights",
    "Strollers",
    "Sun Hats",
    "Sunglasses",
    "Sweat Towels",
    "Sweaters",
    "Sweatpants",
    "Sweatshirts",
    "T-Shirts",
    "Table Lamps",
    "Table Settings",
    "Tablecloths",
    "Tables",
    "Tank Tops",
    "Tanks",
    "Tapestries",
    "Task Lamps",
    "Tea Sets",
    "Tech Organizers",
    "Therapy Tools",
    "Throws",
    "Ties",
    "Toasters",
    "Toiletry Bags",
    "Tongs",
    "Toothbrush Holders",
    "Totes",
    "Towels",
    "Toy Storage",
    "Travel Pillows",
    "Trays",
    "Treats",
    "Trench Coats",
    "Trousers",
    "Typography",
    "Umbrella Stands",
    "Umbrellas",
    "Underwear",
    "Utensils",
    "Vases",
    "Vegan",
    "Vests",
    "Vintage Rugs",
    "Vitamins",
    "Wall Art",
    "Wall Sconces",
    "Water Bottles",
    "Weekenders",
    "Weighted Blankets",
    "Weights",
    "Wet Food",
    "Whisks",
    "Wine Glasses",
    "Wooden Toys",
    "Wool Rugs",
    "Wool Scarves",
    "Wraps",
    "Yoga Mats",
  };

  // Synonyms → allowed tag
  final synonyms = <String, String>{
    // apparel
    'tshirt': 'T-Shirts', 't-shirt': 'T-Shirts', 'tee': 'T-Shirts',
    'hoodie': 'Hoodies',
    'sweatshirt': 'Sweatshirts',
    'sweatpants': 'Sweatpants',
    'sneaker': 'Sneakers',
    'trainer': 'Running Shoes',
    'running shoe': 'Running Shoes',
    'loafer': 'Loafers', 'oxford': 'Oxfords', 'heel': 'Heels', 'flat': 'Flats',
    'puffer': 'Puffer Jackets',
    'trench': 'Trench Coats',
    'overcoat': 'Overcoats',
    'blazer': 'Blazers', 'jacket': 'Jackets', 'denim jacket': 'Denim Jackets',
    'coat': 'Coats', 'parka': 'Parkas', 'peacoat': 'Peacoats', 'vest': 'Vests',
    'skirt': 'Skirts', 'jean': 'Jeans', 'pant': 'Pants', 'trouser': 'Trousers',
    'short': 'Shorts', 'shirt': 'Shirts', 'button down': 'Button Down Shirts',
    'camisole': 'Camisoles', 'slip dress': 'Slip Dresses',
    'maxi dress': 'Maxi Dresses',
    'midi dress': 'Midi Dresses',
    'mini dress': 'Mini Dresses',
    'sweater': 'Sweaters',
    'leggings': 'Leggings',
    'jogger': 'Joggers',
    'hat': 'Hats',
    'scarf': 'Scarves', 'silk scarf': 'Silk Scarves', 'sunglass': 'Sunglasses',
    'purse': 'Purses',
    'crossbody': 'Crossbody Bags',
    'belt bag': 'Belt Bags',
    'bag': 'Totes',
    'bra': 'Bras',
    'bralette': 'Bralettes',
    'sports bra': 'Sports Bras',
    'underwear': 'Underwear',
    'bodysuit': 'Bodysuits',
    'bikini': 'Bikinis',
    'one-piece': 'One-Pieces',
    'rash guard': 'Rash Guards',
    'nightgown': 'Nightgowns', 'pajama': 'Pajamas',
    // jewelry
    'earring': 'Earrings',
    'necklace': 'Necklaces',
    'bracelet': 'Bracelets',
    'ring': 'Rings',
    // beauty
    'lipstick': 'Lipsticks',
    'mascara': 'Mascaras',
    'concealer': 'Concealers',
    'foundation': 'Foundations',
    'serum': 'Serums',
    'cleanser': 'Cleansers',
    'moisturizer': 'Moisturizers',
    'perfume': 'Perfumes',
    'eye cream': 'Eye Creams',
    'eyeshadow': 'Eyeshadows',
    'face mask': 'Face Masks',
    'shampoo': 'Shampoos',
    'conditioner': 'Conditioners',
    'scrub': 'Scrubs',
    'spf': 'Spf',
    'spray': 'Sprays',
    // home & kitchen
    'sofa': 'Sofas',
    'couch': 'Couches',
    'armchair': 'Armchairs',
    'chair': 'Chairs',
    'stool': 'Stools',
    'table lamp': 'Table Lamps',
    'floor lamp': 'Floor Lamps',
    'task lamp': 'Task Lamps',
    'ceiling light': 'Ceiling Lights',
    'chandelier': 'Chandeliers',
    'wall sconce': 'Wall Sconces',
    'coffee table': 'Coffee Tables',
    'side table': 'Side Tables',
    'dining table': 'Dining Tables',
    'dining chair': 'Dining Chairs',
    'sectional': 'Sectionals',
    'mirror': 'Mirrors',
    'vase': 'Vases',
    'planter': 'Planters',
    'picture frame': 'Picture Frames',
    'shelf': 'Shelves',
    'shelving': 'Shelving',
    'curtain': 'Curtains',
    'pillow': 'Pillows',
    'pillowcase': 'Pillowcases',
    'duvet cover': 'Duvet Covers',
    'blanket': 'Blankets',
    'throw': 'Throws',
    'rug': 'Solid Rugs',
    'shag rug': 'Shag Rugs',
    'patterned rug': 'Patterned Rugs',
    'round rug': 'Round Rugs',
    'runner': 'Runners',
    'area rug': 'Area Rugs',
    'natural fiber rug': 'Natural Fiber Rugs',
    'flatweave rug': 'Flatweave Rugs',
    'wool rug': 'Wool Rugs',
    'bath mat': 'Bath Mats',
    'shower curtain': 'Shower Curtains',
    'towel': 'Towels',
    'doormat': 'Doormats',
    'garland': 'Garlands',
    'candle': 'Candles',
    'candleholder': 'Candleholders',
    'diffuser': 'Diffusers',
    'picture book': 'Picture Books',
    'board book': 'Board Books',
    'early reader': 'Early Readers',
    // kitchen & dining
    'blender': 'Blenders',
    'coffee maker': 'Coffee Makers',
    'mug': 'Mugs',
    'plate': 'Plates',
    'bowl': 'Bowls',
    'wine glass': 'Wine Glasses',
    'champagne flute': 'Champagne Flutes',
    'carafe': 'Carafes',
    'pitcher': 'Pitchers',
    'cutlery set': 'Cutlery Sets',
    'cutlery': 'Cutlery',
    'flatware': 'Flatware',
    'knife': 'Cutlery',
    'frying pan': 'Frying Pans',
    'saucepan': 'Saucepans',
    'dutch oven': 'Dutch Ovens',
    'cookware': 'Cookware',
    'bakeware': 'Bakeware',
    'whisk': 'Whisks',
    'spatula': 'Spatulas',
    'tongs': 'Tongs',
    'peeler': 'Peelers',
    'cheese board': 'Cheese Boards',
    'salad server': 'Salad Servers',
    'serving bowl': 'Serving Bowls',
    'serving platter': 'Serving Platters',
    'serving utensil': 'Serving Utensils',
    'tea set': 'Tea Sets',
    'toaster': 'Toasters', 'utensil': 'Utensils', 'tablecloth': 'Tablecloths',
    // tech & wellness
    'smartwatch': 'Smartwatches',
    'tech organizer': 'Tech Organizers',
    'adapter': 'Adapters',
    'monitor stand': 'Monitor Stands', 'blue light glass': 'Blue Light Glasses',
    'yoga mat': 'Yoga Mats',
    'resistance band': 'Resistance Bands',
    'foam roller': 'Foam Rollers',
    'gua sha': 'Gua Sha',
    'vitamin': 'Vitamins',
    'probiotic': 'Probiotics',
    'melatonin': 'Melatonin',
    'meditation aid': 'Meditation Aids',
    'therapy tool': 'Therapy Tools',
    'weight': 'Weights',
  };

  // Materials / Colors / Styles
  final materialWords = <String>{
    'cotton',
    'organic cotton',
    'cotton blend',
    'polyester',
    'recycled polyester',
    'silk',
    'mulberry silk',
    'linen',
    'wool',
    'merino wool',
    'cashmere',
    'denim',
    'leather',
    'genuine leather',
    'faux leather',
    'vegan leather',
    'suede',
    'rayon',
    'viscose',
    'nylon',
    'spandex',
    'elastane',
    'acrylic',
    'modal',
    'bamboo',
    'hemp',
    'canvas',
    'rubber',
    'foam',
    'wood',
    'oak',
    'walnut',
    'rattan',
    'wicker',
    'ceramic',
    'porcelain',
    'stoneware',
    'stainless steel',
    'glass',
    'metal',
    'plastic',
    'silicone',
    'paper',
  };

  final colorWords = <String>{
    'white',
    'black',
    'gray',
    'grey',
    'silver',
    'gold',
    'rose gold',
    'beige',
    'ivory',
    'cream',
    'brown',
    'tan',
    'khaki',
    'navy',
    'blue',
    'light blue',
    'dark blue',
    'teal',
    'green',
    'olive',
    'mint',
    'yellow',
    'orange',
    'red',
    'maroon',
    'burgundy',
    'pink',
    'blush',
    'purple',
    'lilac',
    'violet',
    'multicolor',
    'multi',
    'transparent',
    'clear',
  };

  final styleWords = <String>{
    'casual',
    'formal',
    'vintage',
    'modern',
    'classic',
    'minimalist',
    'boho',
    'bohemian',
    'streetwear',
    'elegant',
    'sporty',
    'romantic',
    'workwear',
    'loungewear',
    'preppy',
    'edgy',
    'retro',
    'luxury',
    'basic',
    'oversized',
    'slim fit',
    'relaxed fit',
    'contemporary',
    'scandinavian',
    'mid-century',
    'industrial',
    'farmhouse',
  };

  // ----------------------------
  // 3) Detect tags
  // ----------------------------
  final selectedTags = <String>{};

  // a) direct matches of allowed tags (phrase-based)
  for (final tag in allowedTags) {
    if (_hasPhrase(tag)) selectedTags.add(tag);
    if (selectedTags.length >= 10) break;
  }

  // b) synonyms → allowed tag
  if (selectedTags.length < 10) {
    for (final entry in synonyms.entries) {
      if (_hasPhrase(entry.key) && allowedTags.contains(entry.value)) {
        selectedTags.add(entry.value);
        if (selectedTags.length >= 10) break;
      }
    }
  }

  // ----------------------------
  // 4) Detect Color / Material / Style (up to 2 each)
  // ----------------------------
  List<String> _pickUpTo2(Iterable<String> pool) {
    final out = <String>[];
    for (final w in pool) {
      if (_hasPhrase(w)) {
        out.add(w);
        if (out.length == 2) break;
      }
    }
    return out;
  }

  final colors = _pickUpTo2(colorWords);
  final materials = _pickUpTo2(materialWords);
  final styles = _pickUpTo2(styleWords);

  // Fallback via JSON-LD simple regex for color/material if still empty
  if (colors.isEmpty) {
    final m = RegExp(
      r'"color"\s*:\s*"([^"]+)"',
      caseSensitive: false,
    ).firstMatch(ldJsonText);
    if (m != null) {
      final c = m.group(1)!.toLowerCase();
      colors.addAll(
        c
            .split(RegExp(r'[\/,]'))
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .take(2),
      );
    }
  }
  if (materials.isEmpty) {
    final m = RegExp(
      r'"material"\s*:\s*"([^"]+)"',
      caseSensitive: false,
    ).firstMatch(ldJsonText);
    if (m != null) {
      final a = m.group(1)!.toLowerCase();
      materials.addAll(
        a
            .split(RegExp(r'[\/,]'))
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .take(2),
      );
    }
  }

  // ----------------------------
  // 5) Infer Category (choose up to 1 from allowed)
  // ----------------------------
  // Buckets of tags → category
  final homeTags = <String>{
    'Accent Lighting',
    'Area Rugs',
    'Armchairs',
    'Bath Mats',
    'Bathrobes',
    'Bed Frames',
    'Bed Skirts',
    'Benches',
    'Baskets',
    'Blankets',
    'Bookcases',
    'Cabinets',
    'Candleholders',
    'Candles',
    'Carafes',
    'Ceiling Lights',
    'Chairs',
    'Chandeliers',
    'Changing Tables',
    'Clocks',
    'Closet Systems',
    'Coffee Tables',
    'Consoles',
    'Couches',
    'Curtains',
    'Cushions',
    'Desk Chairs',
    'Desk Lamps',
    'Desks',
    'Diffusers',
    'Dining Chairs',
    'Dining Sets',
    'Dining Tables',
    'Doormats',
    'Dressers',
    'Entry Tables',
    'Euro Shams',
    'Filing Cabinets',
    'Fire Pits',
    'Floor Lamps',
    'Garlands',
    'Headboards',
    'Hooks',
    'Hampers',
    'Key Bowls',
    'Lanterns',
    'Mirrors',
    'Mobiles',
    'Nightstands',
    'Picture Frames',
    'Pillowcases',
    'Pillows',
    'Planters',
    'Room Sprays',
    'Ropes',
    'Round Rugs',
    'Runner Rugs',
    'Runners',
    'Sectionals',
    'Shelves',
    'Shelving',
    'Side Tables',
    'Soap Dispensers',
    'Sofas',
    'Solid Rugs',
    'Stools',
    'Storage Caddies',
    'Storage Jars',
    'Storage Units',
    'String Lights',
    'Table Lamps',
    'Tablecloths',
    'Tables',
    'Tapestries',
    'Task Lamps',
    'Throws',
    'Towels',
    'Trays',
    'Umbrella Stands',
    'Vases',
    'Wall Art',
    'Wall Sconces',
    'Weighted Blankets',
    'Outdoor Rugs',
    'Outdoor Seating',
    'Outdoor Tables',
    'Natural Fiber Rugs',
    'Flatweave Rugs',
    'Wool Rugs',
    'Vintage Rugs',
  };

  final beautyTags = <String>{
    'Blushes',
    'Body Lotion',
    'Body Wash',
    'Brushes',
    'Cleansers',
    'Concealers',
    'Conditioners',
    'Eye Creams',
    'Eyeshadows',
    'Face Masks',
    'Facial Rollers',
    'Foundations',
    'Hair Dryers',
    'Hair Masks',
    'Led Masks',
    'Lipsticks',
    'Mascaras',
    'Moisturizers',
    'Perfumes',
    'Roll-Ons',
    'Scrubs',
    'Serums',
    'Shampoos',
    'Spf',
    'Sprays',
    'Diffusers',
  };

  final jewelryTags = <String>{
    'Bracelets',
    'Earrings',
    'Necklaces',
    'Rings',
    'Jewelry Organizers',
  };

  final kitchenTags = <String>{
    'Bakeware',
    'Baking',
    'Blenders',
    'Bowls',
    'Carafes',
    'Champagne Flutes',
    'Cheese Boards',
    'Coffee Makers',
    'Cutlery',
    'Cutlery Sets',
    'Cutting Boards',
    'Dutch Ovens',
    'Frying Pans',
    'Glasses',
    'Juicers',
    'Mugs',
    'Napkins',
    'Pasta',
    'Peelers',
    'Pitchers',
    'Plates',
    'Salad Servers',
    'Saucepans',
    'Sauces',
    'Serving Bowls',
    'Serving Platters',
    'Serving Utensils',
    'Spatulas',
    'Tea Sets',
    'Toasters',
    'Tongs',
    'Utensils',
    'Whisks',
    'Table Settings',
  };

  final artDesignTags = <String>{
    'Architecture',
    'Design Theory',
    'Line Drawings',
    'Original Paintings',
    'Photography',
    'Posters',
    'Sculptures',
    'Typography',
    'Wall Art',
  };

  final kidsTags = <String>{
    'Board Books',
    'Picture Books',
    'Early Readers',
    'Car Seats',
    'Changing Tables',
    'Cribs',
    'High Chairs',
    'Mobiles',
    'Onesies',
    'Pillow Beds',
    'Plush Toys',
    'Interactive Toys',
    'Toy Storage',
    'Strollers',
    'Wooden Toys',
  };

  final techTags = <String>{
    'Adapters',
    'Digital',
    'Smartwatches',
    'Tech Organizers',
    'Monitor Stands',
    'Blue Light Glasses',
  };

  final wellnessTags = <String>{
    'Adaptogens',
    'Foam Rollers',
    'Gua Sha',
    'Meditation Aids',
    'Melatonin',
    'Probiotics',
    'Resistance Bands',
    'Therapy Tools',
    'Vitamins',
    'Weights',
    'Yoga Mats',
    'Sweat Towels',
  };

  String determineCategory() {
    // If any strong group matched, pick that category
    bool anyIn(Set<String> group) => selectedTags.any(group.contains);

    if (anyIn(beautyTags)) return 'Beauty';
    if (anyIn(jewelryTags)) return 'Jewelry';
    if (anyIn(kitchenTags)) return 'Kitchen & Dining';
    if (anyIn(artDesignTags)) return 'Art & Design';
    if (anyIn(kidsTags)) return 'Kids';
    if (anyIn(techTags)) return 'Tech';
    if (anyIn(wellnessTags)) return 'Wellness';
    if (anyIn(homeTags)) return 'Home';

    // Apparel / accessories → Men's/Women's Fashion using gender markers
    final maleMarkers = [
      ' men ',
      " men's ",
      ' mens ',
      ' male ',
      ' boy ',
      ' boys ',
      ' him ',
    ];
    final femaleMarkers = [
      ' women ',
      " women's ",
      ' womens ',
      ' female ',
      ' girl ',
      ' girls ',
      ' her ',
      ' lady ',
      ' ladies ',
    ];

    bool hasMale = maleMarkers.any((m) => raw.contains(m));
    bool hasFemale = femaleMarkers.any((f) => raw.contains(f));

    if (hasMale && !hasFemale) return "Men's Fashion";
    if (hasFemale && !hasMale) return "Women's Fashion";

    // If we detected any fashion-like tags, default to Women's Fashion, else Home as safe fallback
    final fashionish = selectedTags.any(
      (t) =>
          allowedTags.contains(t) &&
          !homeTags.contains(t) &&
          !beautyTags.contains(t) &&
          !jewelryTags.contains(t) &&
          !kitchenTags.contains(t) &&
          !artDesignTags.contains(t) &&
          !kidsTags.contains(t) &&
          !techTags.contains(t) &&
          !wellnessTags.contains(t),
    );
    if (fashionish) return "Women's Fashion";

    // Last resort (very rare): guess Home
    return 'Home';
  }

  final category = determineCategory();

  // ----------------------------
  // 6) Compose output string
  // ----------------------------
  final parts = <String>[];
  parts.add(category.toLowerCase());

  final tParts = <String>[];
  if (selectedTags.isNotEmpty) {
    tParts.addAll(selectedTags.take(10));
  }
  for (final c in colors.take(2)) {
    tParts.add(c.toLowerCase());
  }
  for (final m in materials.take(2)) {
    tParts.add(m.toLowerCase());
  }
  for (final s in styles.take(2)) {
    tParts.add(s.toLowerCase());
  }

  // Always include T: even if empty → stays consistent with spec
  parts.add(tParts.join(', ').toLowerCase());

  final resultLine = parts.join(', ');
  return [resultLine];
}

/// Lớp 2: Trích xuất hình ảnh bằng phương pháp suy nghiệm.
List<String> _extractHeuristicImages(
  Document document,
  Uri baseUri,
  String productName,
) {
  final images = <String>{}; // Use Set for automatic deduplication

  // First try to find product-specific containers to reduce scope
  final productContainers = document.querySelectorAll(
    [
      '.product',
      '[class*="gallery"]',
      '[id*="product"]',
      '[class*="product"]',
      '.main-content',
      '#main',
    ].join(', '),
  );

  // If we found product containers, search within them first
  if (productContainers.isNotEmpty) {
    for (final container in productContainers) {
      _extractImagesFromContainer(container, images, baseUri);
      if (images.length >= 10) break; // Limit to reasonable number
    }
  }

  // If we still don't have enough images, search the whole document
  if (images.length < 3) {
    _extractImagesFromContainer(document, images, baseUri);
  }

  return _filterAndRankImages(images.toList(), productName, baseUri);
}

/// Helper method to extract images from a container element or document
void _extractImagesFromContainer(
  dynamic container,
  Set<String> images,
  Uri baseUri,
) {
  final imageElements = container.querySelectorAll('img');
  const imageAttributePriority = ['data-srcset', 'data-src', 'srcset', 'src'];
  const unwantedKeywords = [
    'logo',
    'icon',
    'sprite',
    'avatar',
    'placeholder',
    'loading',
    'spinner',
    'payment',
    'badge',
    'star',
  ];

  for (final img in imageElements) {
    // Skip small images early (likely icons/logos)
    final width = int.tryParse(img.attributes['width'] ?? '');
    final height = int.tryParse(img.attributes['height'] ?? '');
    if ((width != null && width < 100) || (height != null && height < 100)) {
      continue;
    }

    for (final attr in imageAttributePriority) {
      final src = img.attributes[attr];
      if (src != null && src.isNotEmpty) {
        // Quick filter for unwanted images
        final srcLower = src.toLowerCase();
        if (unwantedKeywords.any((kw) => srcLower.contains(kw))) continue;

        // Handle srcset or regular src
        final urlToAdd = attr.contains('srcset') ? _parseSrcset(src) : src;
        final resolvedUrl = _resolveUrl(urlToAdd, baseUri);

        if (resolvedUrl.isNotEmpty) {
          images.add(resolvedUrl);
          if (images.length >= 10) return; // Early return when we have enough
        }
        break; // Found valid source for this img, move to next
      }
    }
  }
}

/// Lớp 3: Cố gắng trích xuất dữ liệu từ JSON nhúng trong các thẻ script.
void _extractEmbeddedJson(Document document, ProductData product, Uri baseUri) {
  final scripts = document.querySelectorAll(
    'script:not([src])',
  ); // Only inline scripts
  final processedTexts =
      <String>{}; // Avoid processing same script multiple times

  for (final script in scripts) {
    final text = script.text.trim();
    if (text.isEmpty || text.length < 50) continue; // Skip very short scripts
    if (processedTexts.contains(text)) continue; // Skip already processed

    processedTexts.add(text);

    // Only process scripts that likely contain product data
    if (!text.contains('product') &&
        !text.contains('variants') &&
        !text.contains('price')) {
      continue;
    }

    // Tìm kiếm Shopify product data specifically
    if (text.contains('variants')) {
      _extractShopifyScriptData(text, product);
    }

    // Tìm kiếm JSON objects khác (with size limit for regex)
    if (text.length < 50000 &&
        (text.contains('product') || text.contains('price'))) {
      // Simplified JSON extraction - look for complete objects
      final jsonMatches = _findJsonObjects(text);

      for (final jsonString in jsonMatches) {
        try {
          final decodedJson = jsonDecode(jsonString);
          _parseJsonLdObject(decodedJson, product);
        } catch (e) {
          // Bỏ qua lỗi phân tích
        }
      }
    }
  }
}

/// Find JSON objects in script text using a more efficient approach
List<String> _findJsonObjects(String text) {
  final jsonObjects = <String>[];
  int braceCount = 0;
  int startIndex = -1;

  for (int i = 0; i < text.length; i++) {
    final char = text[i];

    if (char == '{') {
      if (braceCount == 0) startIndex = i;
      braceCount++;
    } else if (char == '}') {
      braceCount--;
      if (braceCount == 0 && startIndex != -1) {
        final jsonCandidate = text.substring(startIndex, i + 1);
        if (jsonCandidate.length > 50 && jsonCandidate.length < 10000) {
          jsonObjects.add(jsonCandidate);
        }
        startIndex = -1;
      }
    }

    // Safety check to avoid infinite loops
    if (jsonObjects.length >= 10) break;
  }

  return jsonObjects;
}

/// Trích xuất dữ liệu Shopify từ script tags
void _extractShopifyScriptData(String scriptText, ProductData product) {
  // Use pre-compiled pattern for better performance
  final match = _RegexPatterns.shopifyVariantsPattern.firstMatch(scriptText);
  if (match != null) {
    try {
      final variantsString = match.group(1)!;
      // Fix any JSON formatting issues
      final cleanedVariants = variantsString
          .replaceAll(RegExp(r',\s*\}'), '}')
          .replaceAll(RegExp(r',\s*\]'), ']');

      final variantsJson = jsonDecode(cleanedVariants);
      if (variantsJson is List && variantsJson.isNotEmpty) {
        final firstVariant = variantsJson.first;
        if (firstVariant is Map) {
          if (product.price == null && firstVariant.containsKey('price')) {
            product.price = firstVariant['price']?.toString();
          }
          if (product.priceCurrency == null &&
              firstVariant.containsKey('price_currency')) {
            product.priceCurrency = firstVariant['price_currency'] as String?;
          }
        }
      }
    } catch (e) {
      // Continue to next pattern
    }
  }

  // Look for other Shopify patterns with size limits
  if (scriptText.length < 20000) {
    final priceMatch = _RegexPatterns.shopifyPricePattern.firstMatch(
      scriptText,
    );
    if (priceMatch != null && product.price == null) {
      product.price = priceMatch.group(1);
    }

    final currencyMatch = _RegexPatterns.shopifyCurrencyPattern.firstMatch(
      scriptText,
    );
    if (currencyMatch != null && product.priceCurrency == null) {
      product.priceCurrency = currencyMatch.group(1);
    }
  }
}

/// Parse Shopify specific product data
void _parseShopifyProductData(
  Map<String, dynamic> productData,
  ProductData product,
) {
  // Extract basic info
  product.name ??= productData['title'] as String?;
  product.brand ??= productData['vendor'] as String?; // Shopify brand field

  // Extract variants for price and currency
  if (productData.containsKey('variants')) {
    final variants = productData['variants'];
    if (variants is List && variants.isNotEmpty) {
      final firstVariant = variants.first;
      if (firstVariant is Map) {
        product.price ??= firstVariant['price']?.toString();
        product.priceCurrency ??= firstVariant['price_currency'] as String?;
      }
    }
  }

  // Extract images
  if (productData.containsKey('images')) {
    final images = productData['images'];
    if (images is List) {
      for (final img in images) {
        if (img is String) {
          product.addImage(img);
        } else if (img is Map && img.containsKey('src')) {
          product.addImage(img['src'] as String);
        }
      }
    }
  }
}

/// Phân tích srcset để lấy URL tốt nhất.
String _parseSrcset(String srcset) {
  // Use pre-compiled regex for better performance
  final match = _RegexPatterns.srcsetPattern.firstMatch(srcset);
  return match?.group(1) ?? srcset.split(',').first.trim().split(' ').first;
}

/// Lọc và xếp hạng hình ảnh để chọn ra những ảnh phù hợp nhất.
List<String> _filterAndRankImages(
  List<String> imageUrls,
  String productName,
  Uri baseUri,
) {
  if (imageUrls.isEmpty) return imageUrls;

  const unwantedKeywords = [
    'logo',
    'icon',
    'sprite',
    'avatar',
    'placeholder',
    'loading',
    'spinner',
    'payment',
    'badge',
    'star',
    '.svg',
  ];

  final productKeywords = productName
      .toLowerCase()
      .split(_RegexPatterns.whitespacePattern) // Use pre-compiled pattern
      .where((s) => s.length > 2)
      .toList();

  // Filter and resolve URLs
  final filteredImages = <String>[];
  for (final url in imageUrls) {
    final resolvedUrl = _resolveUrl(url, baseUri);
    if (resolvedUrl.isNotEmpty &&
        !unwantedKeywords.any((kw) => resolvedUrl.toLowerCase().contains(kw))) {
      filteredImages.add(resolvedUrl);
    }
  }

  // Simple ranking: prefer images with product keywords in URL
  if (productKeywords.isNotEmpty) {
    filteredImages.sort((a, b) {
      final scoreA = productKeywords
          .where((kw) => a.toLowerCase().contains(kw))
          .length;
      final scoreB = productKeywords
          .where((kw) => b.toLowerCase().contains(kw))
          .length;
      return scoreB.compareTo(scoreA); // Sắp xếp giảm dần
    });
  }

  return filteredImages;
}

/// Chuyển đổi URL tương đối thành URL tuyệt đối.
String _resolveUrl(String relativeUrl, Uri baseUri) {
  if (relativeUrl.isEmpty) return '';
  if (relativeUrl.startsWith('//')) {
    return '${baseUri.scheme}:$relativeUrl';
  }
  if (relativeUrl.startsWith('http')) {
    return relativeUrl;
  }
  try {
    return baseUri.resolve(relativeUrl).toString();
  } catch (e) {
    return '';
  }
}

/// Dọn dẹp và hoàn thiện dữ liệu cuối cùng.
void _finalizeData(ProductData product, Uri baseUri) {
  // Combined string operations for better performance
  if (product.name != null) {
    product.name = product.name!
        .replaceAll(_RegexPatterns.whitespacePattern, ' ')
        .trim();
  }

  if (product.description != null) {
    product.description = product.description!
        .replaceAll(_RegexPatterns.whitespacePattern, ' ')
        .replaceAll(_RegexPatterns.leadingPunctuationPattern, '')
        .trim();
  }

  // Handle price currency extraction BEFORE cleaning price
  if (product.price != null &&
      product.price!.contains('price_currency') &&
      product.priceCurrency == null) {
    final currencyMatch = _RegexPatterns.shopifyCurrencyPattern.firstMatch(
      product.price!,
    );
    if (currencyMatch != null) {
      product.priceCurrency = currencyMatch.group(1);

      // Extract clean price from the JSON
      final priceMatch = _RegexPatterns.shopifyPricePattern.firstMatch(
        product.price!,
      );
      if (priceMatch != null) {
        product.price = priceMatch.group(1);
      }
    }
  }

  // Clean price (AFTER currency extraction)
  if (product.price != null) {
    product.price = product.price!.replaceAll(
      _RegexPatterns.nonNumericPattern,
      '',
    );
  }

  // Fallback currency detection nếu priceCurrency vẫn null
  if (product.price != null &&
      product.price!.isNotEmpty &&
      product.priceCurrency == null) {
    product.priceCurrency = detectCurrencyFromUrl(baseUri);
  }
}
