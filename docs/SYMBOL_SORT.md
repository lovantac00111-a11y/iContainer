# Xếp ống theo hình

Mở game ở **Chế độ Hình Vẽ**, bấm biểu tượng ống nghiệm trên thanh cửa sổ đa nhiệm.
Tiện ích tự tìm các ống và vẽ khung từng biểu tượng. Khung xám là dấu `?`;
khung xanh lam đánh dấu ống. Bấm **Bắt đầu auto** để chạy. Khi đang chạy chỉ
hiện nút **Dừng** nhỏ, có thể kéo và co giãn cùng cửa sổ.

Luật đang hỗ trợ: tối đa 16 ống, mỗi ống 4 ô, mỗi biểu tượng có 4 ô;
chuyển nhóm biểu tượng giống nhau trên cùng vào ống rỗng hoặc cùng biểu tượng
nếu còn chỗ. Bộ đọc dùng nét hình trắng, không dùng màu nền để đặt ID.

Mỗi kịch bản chỉ lấy mẫu ô `?` đầu tiên dưới phần đã biết của mỗi ống.
Với 14 ống chứa bài và 2 ống rỗng, tối đa 14 ô được lấy mẫu; các ô sâu hơn
giữ nguyên là chưa biết. Mẫu phải tuân theo số lượng biểu tượng còn lại.
Các giả thuyết chỉ dùng để chấm điểm nước đi; không được ghi thành kết quả
nhận diện. Bộ giải thực hiện một nước hợp lệ từ ảnh thật, chờ hai ảnh ổn định
xác nhận số ô nguồn/đích đã thay đổi, rồi lấy quyết định mới.

Không bấm **Rút về**, **Hiển thị**, **Chai Rỗng**, hoặc các nút vật phẩm.
Không tự bấm chuyển ải khi chưa có mẫu màn kết quả. Nếu ảnh/hình không rõ,
game không nhận thao tác hoặc không còn nước hợp lệ, tiện ích chờ quét lại
rồi dừng. Mô phỏng thông tin ẩn không bảo đảm thắng mọi ván.

Nhận diện có 13 mẫu hình từ `symbol-sort-hidden.png` và
`symbol-sort-extra-shapes.png` trong `tests/fixtures`, gồm tam giác ngược,
hai vạch dọc và ngũ giác. Hỗ trợ bố cục nhiều hàng với hàng cuối 3 ống và ống
nửa đầy. Ảnh nhỏ
hoặc nén quá mạnh có thể bị từ chối. Các hình mới khác rõ mẫu hiện có được
gán ID riêng khi lộ ra. Khi chưa phân biệt chắc chắn, auto không chuyển ống.

Kiểm tra: `SymbolSortEngineTests.c`, `SymbolSortImageTests.m`. Sinh lại mặt
nạ hình bằng `python tests/generate_symbol_templates.py` (Pillow). Kiểm tra
ảnh không phụ thuộc Vision OCR.

Bộ đọc thử ngưỡng nét trắng 190, rồi 185/180 nếu ảnh đã bị làm mềm khi thu
phóng. Mỗi lần đọc vẫn phải qua kiểm tra độ rõ hình và số lượng biểu tượng;
hai kết quả dự phòng mâu thuẫn sẽ bị từ chối. CI giữ kiểm tra CoreGraphics
chất lượng cao, bổ sung nội suy thấp và ảnh hồi quy bilinear không dùng để
sinh mẫu. Khi lỗi, log ghi ảnh/tỷ lệ/ô/ngưỡng; bitmap được lưu vào artifact
`symbol-sort-failure-image`.
